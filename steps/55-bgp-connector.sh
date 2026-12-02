# shellcheck shell=bash
# Route Server RBAC for the cluster SP, deny-assignment check, BGP Cloud Connector (OLM, manual approval), BGPCloudConfiguration.
STEP_DESC="BGP Cloud Connector + Route Server peering (sessions Established)"
: "${BGPCC_CSV:=bgp-cloud-connector.v1.1.0}"

csv_ok() { ocx get csv "$BGPCC_CSV" -n bgp-cloud-connector -o jsonpath='{.status.phase}' 2>/dev/null | grep -q Succeeded; }
sessions_expected() { echo $(( $(router_nodes | wc -l) * 2 )); }
sessions_up() { [ "$(ocx get bgpsessionstate -n openshift-frr-k8s --no-headers 2>/dev/null | grep -c Established)" -ge "$(sessions_expected)" ]; }
bgpcc_ready() { [ -z "$(ocx get bgpcloudconfiguration cluster -o jsonpath='{range .status.conditions[*]}{.status}{"\n"}{end}' 2>/dev/null | grep -v True)" ] && \
                [ -n "$(ocx get bgpcloudconfiguration cluster -o jsonpath='{.status.conditions[*].status}' 2>/dev/null)" ]; }

step_run() {
  oc_ready || die "No cluster access"
  local cid oid rsid mrg ip
  cid=$(ocx get secret azure-credentials -n kube-system -o jsonpath='{.data.azure_client_id}' | base64 -d)
  oid=$(azq ad sp show --id "$cid" --query id -o tsv)
  rsid=$(azq network routeserver show -g "$RESOURCE_GROUP" -n "$ROUTE_SERVER_NAME" --query id -o tsv)
  [ -n "$oid" ] && [ -n "$rsid" ] || die "Cannot resolve cluster SP or Route Server"
  if ! azq role assignment list --assignee "$oid" --scope "$rsid" --query "[?roleDefinitionName=='Network Contributor'].id" -o tsv | grep -q .; then
    retry 5 30 azv role assignment create --assignee-object-id "$oid" --assignee-principal-type ServicePrincipal \
      --role "Network Contributor" --scope "$rsid" -o none || die "Role assignment on Route Server failed"
  fi
  ok "Cluster SP has Network Contributor on $ROUTE_SERVER_NAME"
  mrg=$(ocx get infrastructure cluster -o jsonpath='{.status.platformStatus.azure.resourceGroupName}')
  azq rest --method GET --url "https://management.azure.com/subscriptions/$SUBSCRIPTION_ID/resourceGroups/$mrg/providers/Microsoft.Authorization/denyAssignments?api-version=2022-04-01" \
    | jq -e --arg o "$oid" 'all(.value[]; any(.properties.excludePrincipals[]?; .id==$o))' >/dev/null \
    || die "Cluster SP is NOT excluded from the managed RG deny assignment: the operator could not enable IP forwarding on worker NICs"
  ok "Cluster SP excluded from managed RG deny assignment"

  ocx apply -f - >/dev/null <<Y || die "BGPCC subscription failed"
apiVersion: v1
kind: Namespace
metadata: {name: bgp-cloud-connector}
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata: {name: bgp-cloud-connector, namespace: bgp-cloud-connector}
spec: {targetNamespaces: [bgp-cloud-connector]}
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata: {name: bgp-cloud-connector, namespace: bgp-cloud-connector}
spec: {channel: stable, installPlanApproval: Manual, name: bgp-cloud-connector, source: redhat-operators, sourceNamespace: openshift-marketplace, startingCSV: $BGPCC_CSV}
Y
  if ! ocx get csv "$BGPCC_CSV" -n bgp-cloud-connector >/dev/null 2>&1; then
    get_ip() { ip=$(ocx get subscription bgp-cloud-connector -n bgp-cloud-connector -o jsonpath='{.status.installplan.name}'); [ -n "$ip" ]; }
    wait_until 600 10 "InstallPlan created" get_ip || die "No InstallPlan for BGP Cloud Connector"
    ocx get installplan "$ip" -n bgp-cloud-connector -o jsonpath='{.spec.clusterServiceVersionNames}' | grep -q "$BGPCC_CSV" \
      || die "InstallPlan $ip does not contain $BGPCC_CSV (refusing to approve)"
    ocx patch installplan "$ip" -n bgp-cloud-connector --type=merge --patch '{"spec":{"approved":true}}' >/dev/null
  fi
  wait_until 900 10 "$BGPCC_CSV Succeeded" csv_ok

  ocx apply -f - >/dev/null <<Y || die "BGPCloudConfiguration failed"
apiVersion: networking.openshift.io/v1beta1
kind: BGPCloudConfiguration
metadata: {name: cluster}
spec:
  platform: Azure
  routerNodeSelector: {$ROUTER_LABEL_KEY: "true"}
  bgp: {localASN: $LOCAL_ASN, livenessDetection: bgp-keepalive}
  azure: {subscriptionID: $SUBSCRIPTION_ID, resourceGroup: $RESOURCE_GROUP, routeServerName: $ROUTE_SERVER_NAME}
Y
  info "The operator creates one Route Server peering per router node (~2.5 min each in Azure)"
  wait_until 2400 20 "BGPCloudConfiguration: all conditions True" bgpcc_ready || { ocx get bgpcloudconfiguration cluster -o yaml | tail -30 >&2; die "BGPCloudConfiguration not ready"; }
  wait_until 900 15 "$(sessions_expected) BGP sessions Established" sessions_up || { ocx get bgpsessionstate -n openshift-frr-k8s >&2; die "BGP sessions not established"; }
}
step_verify() {
  oc_ready && bgpcc_ready && sessions_up && ok "BGP Cloud Connector ready; $(sessions_expected)/$(sessions_expected) sessions Established"
}
