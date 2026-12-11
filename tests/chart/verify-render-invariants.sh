#!/usr/bin/env bash
# What no render may ever say, beyond the two goldens. A golden says what a render is, and a regenerated one blesses any
# change; these fail on a weakened guarantee whatever the golden says: the network, the pods, the Secrets, the Roles, the
# controller's settings, the image digests, and the variants and refusals no golden covers (--set).
set -euo pipefail
source "$(dirname "$0")/common.sh"
values=$TEST_DIR/values
TMPDIR_INV=$(mktemp -d)
trap 'rm -rf "$TMPDIR_INV"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
count() { yq -N "select(.kind == \"$1\") | .metadata.name" | grep -c . || true; }
render_with() { helm template t chart --namespace aisolate --values "$TEST_DIR/digests.yaml" "$@"; }
digest() { echo "sha256:$(printf '%064d' 0 | tr 0 "$1")"; }
settings() { yq -N 'select(.kind == "Deployment" and .metadata.name == "aisolate-controller") | .spec.template.metadata.annotations["aisolate.dev/settings"]'; }
restricted='select(.kind == "Deployment") | select((.spec.template.spec.securityContext.runAsNonRoot != true) or (.spec.template.spec.securityContext.seccompProfile.type != "RuntimeDefault") or ([.spec.template.spec.containers[] | select((.securityContext.allowPrivilegeEscalation != false) or ((.securityContext.capabilities.drop // []) | contains(["ALL"]) | not))] | length > 0)) | .metadata.name'

echo "== render invariants"
helm lint chart --values "$TEST_DIR/digests.yaml" --values "$values/headless.yaml" >/dev/null || fail "helm lint (headless)"
helm lint chart --values "$TEST_DIR/digests.yaml" --values "$values/full.yaml" >/dev/null || fail "helm lint (everything on)"

# prod: the default install, full: everything on (the goldens' two); ui: the AIsolate UI alone, with a provider of its
# own for the dashboard and the CLI.
prod=$(render_with --values "$values/headless.yaml")
full=$(render_with --values "$values/full.yaml")
ui_args=(--values "$values/headless.yaml" --set headless=false --set "platform.backend.image.digest=$(digest d)" --set "platform.frontend.image.digest=$(digest e)" --set platform.identity.operators.issuerUri=https://idp-ops.example.com/realms/aisolate)
ui=$(render_with "${ui_args[@]}")

echo "network: default-deny, no policy opens everything (helm test's own aside), a policy opens every Deployment's pods"
for doc in "$prod" "$ui" "$full"; do
  echo "$doc" | yq -N 'select(.kind == "NetworkPolicy") | .metadata.name' | grep -x default-deny >/dev/null || fail "no default-deny"
  echo "$doc" | yq -N 'select(.kind == "NetworkPolicy" and .metadata.name != "aisolate-test") | select([.spec.ingress[]?, .spec.egress[]?] | any_c(tag == "!!map" and length == 0)) | .metadata.name' | grep . && fail "the policies above admit or let out everything"
  echo "$doc" | yq ea -o json -I0 '[.]' | jq -r '[.[] | select(.kind == "NetworkPolicy") | (.spec.podSelector.matchLabels // {}) | select(. != {})] as $sel | .[] | select(.kind == "Deployment") | .metadata.name as $n | .spec.template.metadata.labels as $l | select([$sel[] | select(to_entries | all($l[.key] == .value))] | length == 0) | $n' | grep . && fail "no NetworkPolicy opens the Deployments above"
done

echo "every Deployment: in the release namespace, restricted, a read-only root, an image by digest, no ServiceAccount token (the controller and the backend aside), no model or tool server of its own"
for doc in "$prod" "$full"; do
  echo "$doc" | yq -N 'select(.kind == "Deployment" and .metadata.namespace != "aisolate") | .metadata.name' | grep . >/dev/null && fail "a Deployment outside aisolate"
  echo "$doc" | yq -N "$restricted" | grep . && fail "the Deployments above do not pass the restricted Pod Security Standard aisolate enforces"
  echo "$doc" | yq -N 'select(.kind == "Deployment" and .metadata.name != "aisolate-controller") | .spec.template.spec.containers[].env[]?.name' | grep -E -x 'AISOLATE_(OLLAMA_URL|TOOL_SERVER_URL|CONTEXT_PREPARATOR_DB_URL)' >/dev/null && fail "a Deployment names a model or tool server: only the pods talk to them"
  echo "$doc" | yq -N 'select(.kind == "Deployment" and .metadata.name != "aisolate-controller" and .metadata.name != "backend") | .spec.template.spec.automountServiceAccountToken' | grep -v '^false$' | grep . >/dev/null && fail "a Deployment mounts a token"
  echo "$doc" | yq -N 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.securityContext.readOnlyRootFilesystem != true) | .name' | grep . && fail "the containers above write their root filesystem"
  echo "$doc" | yq -N 'select(.kind == "Deployment") | .spec.template.spec | (.containers[], .initContainers[]?) | .image' | grep -v '@sha256:' && fail "the images above ship without a digest"
done

echo "peers: the UI reaches nothing; the backend admits the ingress controller, the scraper and, on its ingest port, the airlock and tool server pods; the controller reaches the DNS and the API server"
[ "$(echo "$full" | yq -N 'select(.kind == "NetworkPolicy" and .metadata.name == "ui") | .spec.egress | length')" = 0 ] || fail "the UI may reach something: every API call is the browser's"
ingress_ports() { yq -N "select(.kind == \"NetworkPolicy\" and .metadata.name == \"$1\") | .spec.ingress[].ports[].port" | sort -n | tr '\n' ' '; }
egress_ports() { yq -N "select(.kind == \"NetworkPolicy\" and .metadata.name == \"$1\") | .spec.egress[].ports[].port" | sort -n -u | tr '\n' ' '; }
[ "$(echo "$full" | ingress_ports backend)" = "8080 8085 9464 " ] || fail "the backend admits more than the ingress controller on 8080, the airlock and tool server pods on 8085 and the scraper on 9464: $(echo "$full" | ingress_ports backend)"
ingest_from=$(echo "$full" | yq -N -o json -I0 'select(.kind == "NetworkPolicy" and .metadata.name == "backend") | .spec.ingress[] | select(.ports[].port == 8085) | .from')
[ "$ingest_from" = '[{"podSelector":{"matchLabels":{"aisolate.dev/role":"airlock"}}},{"podSelector":{"matchLabels":{"aisolate.dev/role":"tool-server"}}}]' ] || fail "the backend's ingest port admits more than the airlock and tool server pods: $ingest_from"
[ "$(echo "$full" | ingress_ports ui)" = "3000 " ] || fail "the UI admits more than the ingress controller on 3000: $(echo "$full" | ingress_ports ui)"
[ "$(echo "$prod" | egress_ports aisolate-controller)" = "53 443 6443 8443 " ] || fail "the controller reaches more than the DNS and the API server: $(echo "$prod" | egress_ports aisolate-controller)"
[ "$(echo "$full" | egress_ports backend)" = "53 443 5432 6443 8080 8443 9090 16686 " ] || fail "the backend reaches more than the DNS, its database, the identity provider, the trace store, Prometheus and the API server: $(echo "$full" | egress_ports backend)"
for policy in aisolate-controller backend; do
  to=$(echo "$full" | yq -N "select(.kind == \"NetworkPolicy\" and .metadata.name == \"$policy\") | .spec.egress[] | select(.ports[].port == 6443) | .to[].ipBlock.cidr")
  [ "$to" = 10.0.0.1/32 ] || fail "platform.egress.apiServer.cidr does not narrow the $policy's way to the API server: '$to'"
done
[ "$(yq -N 'select(.platform.egress.apiServer.cidr != null) | .platform.egress.apiServer.cidr' chart/examples/example-values.yaml)" != "" ] || fail "the production example leaves the API server at any address"
render_with --values chart/examples/example-values.yaml >/dev/null || fail "the production example does not render"
public='10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,100.64.0.0/10,127.0.0.0/8,169.254.0.0/16 443 1'
public_rule() { yq -N "select(.kind == \"NetworkPolicy\" and .metadata.name == \"$1\") | .spec.egress[] | select(.to[0].ipBlock.cidr == \"0.0.0.0/0\") | (.to[0].ipBlock.except | join(\",\")) + \" \" + (.ports[0].port | tostring) + \" \" + (.ports | length | tostring)"; }
[ "$(echo "$ui" | public_rule backend)" = "$public" ] || fail "the backend's way to an identity provider outside the cluster is not HTTPS to a public address alone: $(echo "$ui" | public_rule backend)"
[ "$(echo "$full" | public_rule egress-proxy)" = "$public" ] || fail "the proxy's way out is not HTTPS to a public address alone: $(echo "$full" | public_rule egress-proxy)"

echo "exposure: no Ingress routes to a port the design keeps inside (8081 tool servers, 8085 ingest, 9464 management), no Service exposes the management port, the release Service selects the discovery pods alone"
for doc in "$prod" "$full"; do
  echo "$doc" | yq -N 'select(.kind == "Ingress") | .spec.rules[].http.paths[].backend.service.port | (.number, .name)' | grep -x -E '8081|8085|ingest|9464|management' >/dev/null && fail "an Ingress routes to a port the design keeps inside the namespace"
  echo "$doc" | yq -N 'select(.kind == "Service") | .spec.ports[] | (.port, .targetPort)' | grep -x -E '9464|management' >/dev/null && fail "a Service exposes the management port"
  selector=$(echo "$doc" | yq -N -o json -I0 'select(.kind == "Service" and .metadata.name == "aisolate") | .spec.selector')
  [ "$selector" = '{"aisolate.dev/role":"discovery"}' ] || fail "the aisolate Service selects $selector, not the discovery pods alone"
done
tls=$(echo "$full" | yq -N 'select(.kind == "Ingress") | .metadata.name + " " + .spec.tls[0].secretName + " " + (.spec.tls[0].hosts[0] == .spec.rules[0].host | tostring) + " " + .metadata.annotations["cert-manager.io/cluster-issuer"]' | sort | tr '\n' ',')
[ "$tls" = "aisolate aisolate-tls true ca,backend backend-tls true ca,chat chat-tls true ca,keycloak keycloak-tls true ca,ui ui-tls true ca," ] || fail "an Ingress lacks its TLS or the annotations: $tls"

echo "a scraper, by its fixed label in any namespace, reaches the pods that serve metrics on the management port alone, and no other"
scraper='.spec.ingress[]? | select(.from[].podSelector.matchLabels["aisolate.dev/scraper"] == "true") | select(.from[].namespaceSelector | tag == "!!map") | select(.from[].namespaceSelector | length == 0) | .ports[].port'
scraper_port() { yq -N "select(.kind == \"NetworkPolicy\" and .metadata.name == \"$1\") | $scraper"; }
[ "$(echo "$prod" | scraper_port aisolate-controller)" = 9464 ] || fail "the controller's policy does not admit the scraper on 9464 alone: $(echo "$prod" | scraper_port aisolate-controller)"
[ "$(echo "$full" | scraper_port backend)" = 9464 ] || fail "the backend's policy does not admit the scraper on 9464 alone: $(echo "$full" | scraper_port backend)"
for policy in $(echo "$full" | yq -N 'select(.kind == "NetworkPolicy" and .metadata.name != "aisolate-controller" and .metadata.name != "backend") | .metadata.name'); do
  echo "$full" | yq -N "select(.kind == \"NetworkPolicy\" and .metadata.name == \"$policy\")" | grep -q "aisolate.dev/scraper" && fail "the $policy policy admits the scraper: it serves no metrics"
done

echo "the egress proxy: a cidr ingress peer renders, its DNS peer is a real peer, CONNECT to its domains alone and a 403 for the rest"
cidr=$(render_with --values "$values/full.yaml" --set platform.egress.ingressFrom.cidr=10.0.0.0/8 --set platform.egress.ingressFrom.namespaceSelector=null) || fail "a cidr ingress peer does not render"
echo "$cidr" | yq -N 'select(.kind == "NetworkPolicy" and .metadata.name == "egress-proxy") | .spec.egress[0].to[0].namespaceSelector.matchLabels."kubernetes.io/metadata.name"' | grep -x kube-system >/dev/null || fail "the proxy policy's DNS peer is not a namespaceSelector.matchLabels peer"
echo "$cidr" | yq -N 'select(.kind == "NetworkPolicy" and .metadata.name == "egress-proxy") | .spec.egress[0].to[0].port' | grep -v '^null$' | grep . >/dev/null && fail "the proxy policy's DNS peer carries a bare port"
envoy=$(echo "$cidr" | yq -N 'select(.kind == "Deployment" and .metadata.name == "egress-proxy") | .spec.template.metadata.annotations["aisolate.dev/envoy-yaml"]')
vhosts='.static_resources.listeners[].filter_chains[].filters[].typed_config.route_config.virtual_hosts[]'
[ "$(echo "$envoy" | yq -N "[$vhosts | select(.routes | any_c(.route != null)) | .domains[]] | join(\" \")")" = "idp.example.com:443" ] || fail "the proxy lets out more than CONNECT idp.example.com:443: a name not on its domains has a route"
echo "$envoy" | yq -N "$vhosts | select(.name == \"refused\") | .routes[] | select(.direct_response.status != 403)" | grep . && fail "the proxy's catch-all does more than refuse with a 403"

echo "the controller's settings and the proxy's config are in no ConfigMap; the settings carry what the chart decided: the OTLP endpoint only when set, the audit and code URLs only with the UI, the identity provider's peer, the placement"
for doc in "$prod" "$full"; do
  echo "$doc" | yq -N 'select(.kind == "Deployment" and (.metadata.name == "aisolate-controller" or .metadata.name == "egress-proxy")) | .spec.template.spec.volumes[] | select(.configMap) | .name' | grep . && fail "the volumes above are ConfigMaps"
done
for doc in "$prod" "$ui"; do echo "$doc" | yq -N 'select(.kind == "ConfigMap") | .metadata.name' | grep . && fail "the chart renders the ConfigMaps above"; done
[ "$(echo "$prod" | settings | yq -N '.aisolate.controller.observability.otlpEndpoint')" = "" ] || fail "headless renders an OTLP endpoint nobody set"
[ "$(echo "$full" | settings | yq -N '.aisolate.controller.observability.otlpEndpoint')" = "http://otel-collector.monitoring.svc:4318" ] || fail "the settings lack the OTLP endpoint full.yaml sets"
[ "$(echo "$full" | settings | yq -N '.aisolate.controller.audit.url')" = "http://backend.aisolate.svc:8085/v1/audit/events" ] || fail "headless=false does not point the airlock pods at the backend's ingest: $(echo "$full" | settings | yq -N '.aisolate.controller.audit.url')"
[ "$(echo "$prod" | settings | yq -N '.aisolate.controller.audit.url')" = "" ] || fail "headless points the airlock pods at a backend it has not: $(echo "$prod" | settings | yq -N '.aisolate.controller.audit.url')"
[ "$(echo "$full" | settings | yq -N '.aisolate.controller.code.url')" = "http://backend.aisolate.svc:8085/v1/code" ] || fail "headless=false does not point the pods at the backend's code: $(echo "$full" | settings | yq -N '.aisolate.controller.code.url')"
[ "$(echo "$prod" | settings | yq -N '.aisolate.controller.code.url')" = "" ] || fail "headless points the pods at a backend it has not: $(echo "$prod" | settings | yq -N '.aisolate.controller.code.url')"
[ "$(echo "$full" | settings | yq -N -o json -I0 '.aisolate.controller.scheduling | [.nodeSelector, .tolerations]' | jq -S -c .)" = '[{"pool":"robot"},[{"effect":"NoSchedule","key":"pool","operator":"Equal","value":"robot"}]]' ] || fail "the controller's settings do not carry the placement for the pods it renders"
[ "$(echo "$prod" | settings | yq -N -o json -I0 '.aisolate.controller.scheduling | [.nodeSelector, .tolerations]' | jq -S -c .)" = '[{},[]]' ] || fail "the controller's settings carry a placement nobody set"
placement() { yq -N -o json -I0 "select(.kind == \"$1\") | {\"n\": .spec${2-.template.spec}.nodeSelector, \"t\": .spec${2-.template.spec}.tolerations}" | jq -S -c '[.n, .t]' | sort -u; }
unplaced=$(render_with --values "$values/full.yaml" --set platform.scheduling.nodeSelector=null --set platform.scheduling.tolerations=null)
for doc in "$prod" "$unplaced"; do
  [ "$(echo "$doc" | placement Deployment)" = "[null,null]" ] && [ "$(echo "$doc" | placement Pod '')" = "[null,null]" ] || fail "a Deployment or the helm test pod carries a placement nobody set: $(echo "$doc" | placement Deployment) $(echo "$doc" | placement Pod '')"
done
settings_identity() { settings | yq -N -o json -I0 '.aisolate.controller.identity'; }
[ "$(echo "$full" | settings_identity | jq -r '.issuerUri + " " + .jwkSetUri + " " + .egress.podSelector["[app]"] + " " + (.egress.port | tostring)')" = "https://keycloak.example.com/realms/acme http://keycloak.aisolate.svc:8080/realms/acme/protocol/openid-connect/certs keycloak 8080" ] \
  || fail "the pods do not take the users realm of the chart's Keycloak, its in-cluster keys and its peer: $(echo "$full" | settings_identity)"

echo "Roles: the backend writes no ConfigMap and no pod, creates and deletes the airlocks' Secrets and never reads them, applies the four kinds; the controller watches the four kinds and writes their status"
role='select(.kind == "Role" and .metadata.name == "backend-apply") | .rules[]'
echo "$full" | yq -N "$role | select(.resources[] == \"configmaps\") | .verbs[]" | grep . && fail "the backend may write ConfigMaps: the code no longer travels as one"
echo "$full" | yq -N "$role | select(.resources[] == \"pods\") | .verbs[]" | grep -x list >/dev/null || fail "the backend cannot list pods to wait for them"
echo "$full" | yq -N "$role | select(.resources[] == \"pods\") | .verbs[]" | grep -x -E 'delete|create|update|patch' >/dev/null && fail "the backend may write pods: read-only, the controller owns them"
secret_verbs=$(echo "$full" | yq -N "$role | select(.resources | any_c(test(\"^(secrets|[*])\$\"))) | .verbs[]" | sort | tr '\n' ' ')
[ "$secret_verbs" = "create delete " ] || fail "the backend's Secret verbs are '$secret_verbs', expected create and delete only: get, list, watch, patch and update return the data"
[ "$(echo "$full" | yq -N "$role | select(.resources[] == \"globals\") | .verbs[]" | sort | tr '\n' ' ')" = "create delete get list patch update " ] || fail "the backend cannot apply the Global"
controller_verbs() { echo "$prod" | yq -N "select(.kind == \"Role\" and .metadata.name == \"aisolate-controller\") | .rules[] | select(.resources[] == \"$1\") | .verbs[]" | sort | tr '\n' ' '; }
[ "$(echo "$full" | yq -N "$role | select(.resources[] == \"airlockversions\") | .verbs[]" | sort | tr '\n' ' ')" = "create delete get list patch update " ] || fail "the backend cannot apply the AirlockVersions"
for kind in globals spaces airlocks airlockversions; do
  [ "$(controller_verbs $kind)" = "get list watch " ] || fail "the controller cannot get, list and watch $kind"
  [ "$(controller_verbs $kind/status)" = "get patch update " ] || fail "the controller cannot write the $kind' status"
done

echo "generated Secrets: long, one checksum on the pods that share one, no password is a literal, the backend alone holds the credentials key, the backend's pod alone is given the person keys' master key, that master key carries Helm's keep policy, the headless install generates none"
secret_len() { echo "$full" | yq -N "select(.kind == \"Secret\" and .metadata.name == \"$1\") | .data.$2 | @base64d | length"; }
[ "$(secret_len db password)" = 32 ] || fail "the db Secret's password is not 32 generated characters"
[ "$(secret_len audit-ingest key)" = 48 ] || fail "the audit-ingest Secret's key is not 48 generated characters"
[ "$(secret_len credentials-key key)" = 64 ] || fail "the credentials-key Secret's key is not 64 generated characters"
# The master key is bytes, not characters: the backend reads them in base64, so the manifest carries them encoded twice.
# The shell decodes them, since yq's @base64d refuses what is not text.
[ "$(echo "$full" | yq -N 'select(.kind == "Secret" and .metadata.name == "audit-key") | .data.key' | base64 --decode | base64 --decode | wc -c | tr -d ' ')" = 32 ] || fail "the audit-key Secret's key is not 32 generated bytes in base64"
# Helm deletes what a release no longer holds: on an uninstall, on a rollback to a revision without the Secret, once an existing
# Secret is named. A master key generated again opens none of the keys wrapped under the deleted one, so the generated Secret
# carries the policy that makes Helm leave it. The value is compared as Helm compares it on an upgrade and a rollback: exactly.
[ "$(echo "$full" | yq -N 'select(.kind == "Secret" and .metadata.name == "audit-key") | .metadata.annotations["helm.sh/resource-policy"]')" = keep ] || fail "the generated audit-key Secret does not carry helm.sh/resource-policy: keep: Helm would delete the master key on an uninstall, on a rollback or once an existing Secret is named"
rolls() { echo "$full" | yq -N "select(.kind == \"Deployment\" and ($2)) | .spec.template.metadata.annotations[\"checksum/$1\"] | select(. != null)" | sort | uniq -c | awk '{print $1}'; }
[ "$(rolls db-password '.metadata.name == "db" or .metadata.name == "backend"')" = 2 ] || fail "the db and the backend pods do not roll on the same password"
[ "$(rolls audit-ingest-key '.metadata.name == "aisolate-controller" or .metadata.name == "backend"')" = 2 ] || fail "the controller and the backend do not roll on the same ingest key"
[ "$(rolls credentials-key '.metadata.name == "backend"')" = 1 ] || fail "the backend does not roll on the credentials key"
master_rolls=$(echo "$full" | yq -N 'select(.spec.template.metadata.annotations["checksum/audit-key"] != null) | .kind + "/" + .metadata.name' | tr '\n' ' ')
[ "$master_rolls" = "Deployment/backend " ] || fail "the pods that roll on the master key are '$master_rolls', expected the backend's Deployment alone"
echo "$full" | yq -N 'select(.kind == "Deployment") | .spec.template.spec.containers[].env[]? | select(.name | test("PASSWORD")) | select(.value != null) | .name' | grep . && fail "a password above is a literal, not a Secret"
[ "$(echo "$full" | yq -N 'select(.kind == "Deployment" and .metadata.name == "backend") | .spec.template.spec.containers[].env[]? | select(.name == "AISOLATE_CREDENTIALS_KEY") | .valueFrom.secretKeyRef | .name + "/" + .key')" = "credentials-key/key" ] || fail "the backend does not read the credentials key from the Secret"
echo "$full" | yq -N 'select(.kind == "Deployment" and .metadata.name == "aisolate-controller") | .spec.template.spec.containers[].env[]? | select(.name == "AISOLATE_CREDENTIALS_KEY") | .name' | grep . >/dev/null && fail "the controller reads the credentials key it must not hold"
[ "$(echo "$full" | yq -N 'select(.kind == "Deployment" and .metadata.name == "backend") | .spec.template.spec.containers[].env[]? | select(.name == "AISOLATE_AUDIT_KEY") | .valueFrom.secretKeyRef | .name + "/" + .key')" = "audit-key/key" ] || fail "the backend does not read the master key from the audit-key Secret"
newkeys() { echo "$1" | yq -N 'select(.kind == "Deployment" and .metadata.name == "backend") | .spec.template.spec.containers[].env[]? | select(.name == "AISOLATE_AUDIT_KEYS_NEW_PER_MINUTE") | .value'; }
[ "$(newkeys "$full")" = 60 ] || fail "the backend does not carry the default rate of new person keys, 60 a minute"
nk=platform.audit.keys.newPerMinute
for ok in "--set $nk=5:5" "--set $nk=1:1" "--set $nk=2147483647:2147483647" "--set-json $nk=1000000:1000000"; do
  [ "$(newkeys "$(render_with --values "$values/full.yaml" ${ok%:*})")" = "${ok#*:}" ] || fail "platform.audit.keys.newPerMinute (${ok%:*}) does not reach the backend as ${ok#*:}: the backend binds an int and cannot read 1e+06"
done
# --set-json keeps a number a number, as a values file does (--set 1.5 is a string, which the schema refuses before the template runs).
for bad in "--set $nk=0" "--set $nk=-1" "--set-json $nk=1.5" "--set-json $nk=2147483648" "--set-json $nk=null"; do
  err=$(render_with --values "$values/full.yaml" $bad 2>&1 >/dev/null) && fail "the chart rendered $bad, which is not a whole number from 1 to 2147483647"
  case "$err" in *"$nk must be a whole number from 1 to 2147483647"*) ;; *) fail "$bad was refused, but not by the template's message: $err" ;; esac
done
render_with --values "$values/full.yaml" --set "$nk=many" >/dev/null 2>&1 && fail "the chart rendered $nk=many"
# The gateway's three limits reach the controller's settings and, the two of them, the backend, as whole numbers; each bound is refused by the template.
gw() { echo "$1" | settings | yq '.aisolate.controller.gateway.'"$2"; }
genv() { echo "$1" | yq -N 'select(.kind == "Deployment" and .metadata.name == "backend") | .spec.template.spec.containers[].env[]? | select(.name == "AISOLATE_GATEWAY_'"$2"'") | .value'; }
[ "$(gw "$full" maxRequestBytes)" = 1048576 ] && [ "$(gw "$full" maxAnswerBytes)" = 1048576 ] && [ "$(gw "$full" auditBufferBytes)" = 268435456 ] || fail "the controller's settings do not carry the gateway's default limits"
[ "$(genv "$full" MAX_REQUEST_BYTES)" = 1048576 ] && [ "$(genv "$full" MAX_ANSWER_BYTES)" = 1048576 ] || fail "the backend does not carry the gateway's default limits"
gwv=$(render_with --values "$values/full.yaml" --set-json platform.gateway.maxRequestBytes=5000000 --set-json platform.gateway.maxAnswerBytes=2147483647 --set-json platform.gateway.auditBufferBytes=1048576)
[ "$(gw "$gwv" maxRequestBytes)" = 5000000 ] && [ "$(genv "$gwv" MAX_REQUEST_BYTES)" = 5000000 ] || fail "platform.gateway.maxRequestBytes does not reach the controller and the backend as 5000000: an integer binds, 5e+06 does not"
[ "$(gw "$gwv" maxAnswerBytes)" = 2147483647 ] && [ "$(genv "$gwv" MAX_ANSWER_BYTES)" = 2147483647 ] && [ "$(gw "$gwv" auditBufferBytes)" = 1048576 ] || fail "the gateway's limits at their bounds do not reach the controller and the backend"
for g in maxRequestBytes:1 maxAnswerBytes:1 auditBufferBytes:1048576; do
  gk=platform.gateway.${g%:*}; gmin=${g#*:}
  for bad in "$gk=$((gmin - 1))" "$gk=2147483648" "$gk=1.5" "$gk=null"; do
    err=$(render_with --values "$values/full.yaml" --set-json "$bad" 2>&1 >/dev/null) && fail "the chart rendered $bad, which is not a whole number from $gmin to 2147483647"
    case "$err" in *"$gk must be a whole number from $gmin to 2147483647"*) ;; *) fail "$bad was refused, but not by the template's message: $err" ;; esac
  done
done
# The audit openings' four settings reach the backend quoted, and each bound is refused by the template.
opening() { echo "$1" | yq -N 'select(.kind == "Deployment" and .metadata.name == "backend") | .spec.template.spec.containers[].env[]? | select(.name == "AISOLATE_AUDIT_OPENINGS_'"$2"'") | .value'; }
for pair in APPROVALS:2 MAX_DAYS:31 HOURS:8 LAPSE_DAYS:7; do
  [ "$(opening "$full" "${pair%:*}")" = "${pair#*:}" ] || fail "the backend does not carry the default AISOLATE_AUDIT_OPENINGS_${pair%:*}, ${pair#*:}"
done
op=platform.audit.openings
[ "$(opening "$(render_with --values "$values/full.yaml" --set-json $op.hours=1000000)" HOURS)" = 1000000 ] || fail "$op.hours=1000000 does not reach the backend as 1000000"
[ "$(opening "$(render_with --values "$values/full.yaml" --set $op.approvals=1)" APPROVALS)" = 1 ] || fail "$op.approvals=1 does not reach the backend as 1"
for bad in "--set $op.approvals=0" "--set $op.approvals=3" "--set-json $op.approvals=1.5" "--set-json $op.approvals=null"; do
  err=$(render_with --values "$values/full.yaml" $bad 2>&1 >/dev/null) && fail "the chart rendered $bad"
  case "$err" in *"$op.approvals must be 1 or 2"*) ;; *) fail "$bad was refused, but not by the template's message: $err" ;; esac
done
# maxDays and hours are bound by the backend's int; lapseDays by a hundred years, which the database counts back from now.
for setting in maxDays:MAX_DAYS:2147483647 hours:HOURS:2147483647 lapseDays:LAPSE_DAYS:36500; do
  IFS=: read -r name env most <<< "$setting"
  for ok in 1 "$most"; do
    [ "$(opening "$(render_with --values "$values/full.yaml" --set-json $op.$name=$ok)" "$env")" = "$ok" ] || fail "$op.$name=$ok does not reach the backend as $ok"
  done
  for bad in "--set $op.$name=-1" "--set $op.$name=0" "--set-json $op.$name=1.5" "--set-json $op.$name=$((most + 1))" "--set-json $op.$name=null"; do
    err=$(render_with --values "$values/full.yaml" $bad 2>&1 >/dev/null) && fail "the chart rendered $bad"
    case "$err" in *"$op.$name must be a whole number from 1 to $most"*) ;; *) fail "$bad was refused, but not by the template's message: $err" ;; esac
  done
done
# The whole render, the controller's settings included: the backend's variable is the one place the name may stand.
master_named=$(echo "$full" | grep -o -w AISOLATE_AUDIT_KEY | grep -c . || true)
[ "$master_named" = 1 ] || fail "the render names AISOLATE_AUDIT_KEY $master_named times, expected once: on the backend, and on no other pod"
# Under another variable's name, through an envFrom or as a volume a pod holds the key all the same, and a Pod or a Job as
# much as a Deployment; and the controller renders the airlock and tool server pods from the settings its annotation holds
# as one string. So no object but the backend's Deployment may name the Secret: whatever its kind, inside whatever string.
master_readers=$(echo "$full" | yq ea -o json -I0 '[.]' | jq -r '[.[] | select(.kind != "Secret") | select([.. | strings | select(test("\\baudit-key\\b"))] | length > 0) | .kind + "/" + .metadata.name] | join(" ")')
[ "$master_readers" = "Deployment/backend" ] || fail "the objects that name the Secret audit-key are '$master_readers', expected the backend's Deployment alone"
for generated in db audit-ingest credentials-key audit-key; do
  echo "$prod" | yq -N "select(.kind == \"Secret\" and .metadata.name == \"$generated\") | .metadata.name" | grep . >/dev/null && fail "headless renders the Secret $generated nobody uses"
done
db_policy=$(echo "$full" | yq -N 'select(.kind == "NetworkPolicy" and .metadata.name == "db")' | yq -o json -I0 '[.spec.ingress, .spec.egress]')
[ "$db_policy" = '[[{"from":[{"podSelector":{"matchLabels":{"app":"backend"}}}],"ports":[{"port":5432,"protocol":"TCP"}]}],[]]' ] || fail "the db policy admits more than the backend on 5432, or lets the database out: $db_policy"

echo "an installer's existingSecret replaces the generated one: the chart renders none of its own, no pod rolls on a checksum of a key it cannot read, the pods read the installer's"
own_secret() { # parameter, generated Secret, checksum annotation (none: empty), env names read, "readers:Secret/key" expected
  local own
  own=$(render_with --values "$values/full.yaml" --set "$1=mine")
  echo "$own" | yq -N "select(.kind == \"Secret\" and .metadata.name == \"$2\") | .metadata.name" | grep . >/dev/null && fail "with $1 the chart still renders its own $2 Secret"
  if [ -n "$3" ]; then
    echo "$own" | yq -N "select(.kind == \"Deployment\") | select(.spec.template.metadata.annotations[\"checksum/$3\"] != null) | .metadata.name" | grep . >/dev/null && fail "with $1 a Deployment still rolls on a checksum of a key the chart cannot read"
  fi
  [ "$(echo "$own" | yq -N "select(.kind == \"Deployment\") | .spec.template.spec.containers[].env[]? | select(.name | test(\"$4\")) | .valueFrom.secretKeyRef | .name + \"/\" + .key" | sort | uniq -c | awk '{print $1 ":" $2}' | tr '\n' ' ')" = "$5" ] || fail "with $1 the pods do not read the installer's Secret from the right keys"
}
own_secret persistence.postgres.existingSecret db db-password '^(POSTGRES|AISOLATE_DB)_PASSWORD$' "2:mine/password "
own_secret platform.audit.existingSecret audit-ingest audit-ingest-key '^AISOLATE_(AUDIT_INGEST_KEY|CONTROLLER_AUDIT_INGESTKEY)$' "2:mine/key "
own_secret platform.credentials.existingSecret credentials-key credentials-key '^AISOLATE_CREDENTIALS_KEY$' "1:mine/key "
own_secret platform.audit.keys.existingSecret audit-key audit-key '^AISOLATE_AUDIT_KEY$' "1:mine/key "
own_secret platform.keycloak.existingSecret keycloak "" '^(KC_BOOTSTRAP_ADMIN|ADMIN|DEVELOPER|AUDITOR|JANE|JOHN)_PASSWORD$' "2:mine/admin-password 1:mine/auditor-password 1:mine/developer-password 1:mine/jane-password 1:mine/john-password "

echo "the key service: secret by default; aws-kms generates no master key and names none, gives the backend its KMS key (its Region and endpoint when set), reaches KMS through its peer or public HTTPS and the credentials through theirs, annotates the backend's ServiceAccount, hands static keys to the backend alone; another provider, a key id that is not a key ARN and a peer without a port are refused; headless is untouched"
arn=arn:aws:kms:eu-west-2:111122223333:key/1234abcd-12ab-34cd-56ef-1234567890ab
kms_args=(--values "$values/full.yaml" --set platform.audit.keys.provider=aws-kms --set "platform.audit.keys.awsKms.keyId=$arn")
kms=$(render_with "${kms_args[@]}")
key_vars() { yq -N 'select(.kind == "Deployment" and .metadata.name == "backend") | .spec.template.spec.containers[].env[] | select(.name | test("^AISOLATE_AUDIT_KEYS_(PROVIDER|AWS_KMS_.*)$")) | .name + "=" + .value' | LC_ALL=C sort | tr '\n' ' '; }
sa_annotations() { yq -N -o json -I0 "select(.kind == \"ServiceAccount\" and .metadata.name == \"$1\") | .metadata.annotations"; }
for doc in "$ui" "$full"; do
  [ "$(echo "$doc" | key_vars)" = "AISOLATE_AUDIT_KEYS_PROVIDER=secret " ] || fail "the default backend does not name the secret key service alone: $(echo "$doc" | key_vars)"
  [ "$(echo "$doc" | sa_annotations backend)" = null ] || fail "the default backend's ServiceAccount carries annotations: $(echo "$doc" | sa_annotations backend)"
done
echo "$kms" | yq -N 'select(.kind == "Secret" and .metadata.name == "audit-key") | .metadata.name' | grep . >/dev/null && fail "aws-kms still generates the audit-key Secret: a master key no pod reads"
echo "$kms" | yq -N 'select(.spec.template.metadata.annotations["checksum/audit-key"] != null) | .kind + "/" + .metadata.name' | grep . && fail "with aws-kms the objects above roll on a master key there is not"
[ "$(echo "$kms" | grep -o -w AISOLATE_AUDIT_KEY | grep -c . || true)" = 0 ] || fail "with aws-kms the render names AISOLATE_AUDIT_KEY: the backend would read a master key"
kms_named=$(echo "$kms" | yq ea -o json -I0 '[.]' | jq -r '[.[] | select([.. | strings | select(test("\\baudit-key\\b"))] | length > 0) | .kind + "/" + .metadata.name] | join(" ")')
[ -z "$kms_named" ] || fail "with aws-kms the objects '$kms_named' name the Secret audit-key"
[ "$(echo "$kms" | key_vars)" = "AISOLATE_AUDIT_KEYS_AWS_KMS_KEY_ID=$arn AISOLATE_AUDIT_KEYS_PROVIDER=aws-kms " ] || fail "with aws-kms the backend does not name the provider and the key ARN alone: $(echo "$kms" | key_vars)"
located=$(render_with "${kms_args[@]}" --set platform.audit.keys.awsKms.region=eu-west-2 --set platform.audit.keys.awsKms.endpoint=http://kms.example.com:8080)
[ "$(echo "$located" | key_vars)" = "AISOLATE_AUDIT_KEYS_AWS_KMS_ENDPOINT=http://kms.example.com:8080 AISOLATE_AUDIT_KEYS_AWS_KMS_KEY_ID=$arn AISOLATE_AUDIT_KEYS_AWS_KMS_REGION=eu-west-2 AISOLATE_AUDIT_KEYS_PROVIDER=aws-kms " ] \
  || fail "the backend does not take the Region and the endpoint set: $(echo "$located" | key_vars)"
# KMS's Regional endpoint is a public address, unless a peer names the way (a VPC endpoint); EKS Pod Identity's agent is link-local,
# which the public rule excepts, so the credentials take a rule of their own.
[ "$(echo "$kms" | public_rule backend)" = "$public" ] || fail "with aws-kms and no peer the backend's way to KMS is not HTTPS to a public address alone: $(echo "$kms" | public_rule backend)"
peer_rule() { yq -N -o json -I0 "select(.kind == \"NetworkPolicy\" and .metadata.name == \"backend\") | .spec.egress[] | select(.to[0].ipBlock.cidr == \"$1\") | {\"to\": .to, \"ports\": .ports}"; }
open_rules() { yq -N 'select(.kind == "NetworkPolicy" and .metadata.name == "backend") | .spec.egress[] | select((.to // []) | any_c(.ipBlock.cidr == "0.0.0.0/0")) | .to[].ipBlock.cidr' | grep -c . || true; }
peered=$(render_with "${kms_args[@]}" --set platform.audit.keys.awsKms.egress.cidr=10.20.0.0/16 --set platform.audit.keys.awsKms.egress.port=443 \
  --set platform.audit.keys.awsKms.credentialsEgress.cidr=169.254.170.23/32 --set platform.audit.keys.awsKms.credentialsEgress.port=80)
[ "$(echo "$peered" | peer_rule 10.20.0.0/16)" = '{"to":[{"ipBlock":{"cidr":"10.20.0.0/16"}}],"ports":[{"port":443,"protocol":"TCP"}]}' ] || fail "the backend does not reach KMS's peer on 443 alone: $(echo "$peered" | peer_rule 10.20.0.0/16)"
[ "$(echo "$peered" | open_rules)" = "$(echo "$full" | open_rules)" ] || fail "with KMS's peer the backend still reaches public addresses the default render does not"
[ "$(echo "$peered" | peer_rule 169.254.170.23/32)" = '{"to":[{"ipBlock":{"cidr":"169.254.170.23/32"}}],"ports":[{"port":80,"protocol":"TCP"}]}' ] || fail "the backend does not reach the credentials' peer on 80 alone: $(echo "$peered" | peer_rule 169.254.170.23/32)"
[ -z "$(echo "$kms" | peer_rule 169.254.170.23/32)" ] || fail "the backend reaches a credentials peer nobody named"
role_arn='{"eks.amazonaws.com/role-arn":"arn:aws:iam::111122223333:role/aisolate-backend"}'
annotated=$(render_with "${kms_args[@]}" --set-json "platform.audit.keys.awsKms.serviceAccountAnnotations=$role_arn")
[ "$(echo "$annotated" | sa_annotations backend)" = "$role_arn" ] || fail "with aws-kms the backend's ServiceAccount does not carry its annotations: $(echo "$annotated" | sa_annotations backend)"
[ "$(echo "$annotated" | sa_annotations aisolate-controller)" = null ] || fail "the controller's ServiceAccount carries the backend's AWS role"
[ "$(render_with --values "$values/full.yaml" --set-json "platform.audit.keys.awsKms.serviceAccountAnnotations=$role_arn" | sa_annotations backend)" = null ] || fail "with secret the backend's ServiceAccount carries an AWS role it has no use for"
aws_keys() { yq -N 'select(.kind == "Deployment" or .kind == "Pod") | .metadata.name as $n | (.spec.template.spec // .spec) | (.containers[], .initContainers[]?) | .env[]? | select(.name | test("^AWS_")) | $n + ":" + .name + ":" + (.valueFrom.secretKeyRef.name // "literal") + "/" + (.valueFrom.secretKeyRef.key // "")' | LC_ALL=C sort | tr '\n' ' '; }
[ -z "$(echo "$kms" | aws_keys)" ] || fail "without credentialsSecret a pod is given AWS keys: $(echo "$kms" | aws_keys)"
static=$(render_with "${kms_args[@]}" --set platform.audit.keys.awsKms.credentialsSecret=mine)
[ "$(echo "$static" | aws_keys)" = "backend:AWS_ACCESS_KEY_ID:mine/AWS_ACCESS_KEY_ID backend:AWS_SECRET_ACCESS_KEY:mine/AWS_SECRET_ACCESS_KEY " ] || fail "the static keys do not reach the backend alone, from the Secret: $(echo "$static" | aws_keys)"
static_named=$(echo "$static" | yq ea -o json -I0 '[.]' | jq -r '[.[] | select([.. | strings | select(test("\\bmine\\b"))] | length > 0) | .kind + "/" + .metadata.name] | join(" ")')
[ "$static_named" = "Deployment/backend" ] || fail "the objects that name the static keys' Secret are '$static_named', expected the backend's Deployment alone"
refused() { # what the message must name, then the render's arguments
  local expect=$1 err; shift
  err=$(render_with "$@" 2>&1 >/dev/null) && fail "the chart rendered $*"
  case "$err" in *"$expect"*) ;; *) fail "$* was refused, but not naming $expect: $err" ;; esac
}
# The schema admits any string here: the template's message is the refusal, with the schema and without it.
for skip in "" --skip-schema-validation; do
  refused "platform.audit.keys.provider must be secret or aws-kms" --values "$values/full.yaml" --set platform.audit.keys.provider=hsm $skip
done
refused platform.audit.keys.awsKms.keyId --values "$values/full.yaml" --set platform.audit.keys.provider=aws-kms
# The backend refuses these at start, and Recreate stops the running one first. A key id is no secret, but a mistaken value
# may be anything: the message names the form, never the value.
for bad in alias/aisolate arn:aws:kms:eu-west-2:111122223333:alias/aisolate 1234abcd-12ab-34cd-56ef-1234567890ab; do
  refused platform.audit.keys.awsKms.keyId --values "$values/full.yaml" --set platform.audit.keys.provider=aws-kms --set "platform.audit.keys.awsKms.keyId=$bad"
  render_with --values "$values/full.yaml" --set platform.audit.keys.provider=aws-kms --set "platform.audit.keys.awsKms.keyId=$bad" 2>&1 | grep -F -- "$bad" && fail "the refusal of a key id shows the value"
done
refused platform.audit.keys.awsKms.egress.port "${kms_args[@]}" --set platform.audit.keys.awsKms.egress.cidr=10.20.0.0/16
refused platform.audit.keys.awsKms.credentialsEgress.port "${kms_args[@]}" --set platform.audit.keys.awsKms.credentialsEgress.cidr=169.254.170.23/32
refused platform.audit.keys.awsKms.egress "${kms_args[@]}" --set platform.audit.keys.awsKms.egress.port=443
headless_kms=$(render_with --values "$values/headless.yaml" --set platform.audit.keys.provider=aws-kms --set "platform.audit.keys.awsKms.keyId=$arn" \
  --set platform.audit.keys.awsKms.egress.cidr=10.20.0.0/16 --set platform.audit.keys.awsKms.egress.port=443 \
  --set platform.audit.keys.awsKms.credentialsSecret=mine --set-json "platform.audit.keys.awsKms.serviceAccountAnnotations=$role_arn")
[ "$headless_kms" = "$prod" ] || fail "aws-kms changes the headless render, which has no backend: $(diff <(echo "$prod") <(echo "$headless_kms") | head -20)"

echo "the backend validates the operators' issuer when it has one, else the users'; its keys follow the issuer; the chart's Keycloak is the default, a named provider wins"
issuer() { echo "$1" | yq -N 'select(.kind == "Deployment" and .metadata.name == "backend") | .spec.template.spec.containers[].env[]? | select(.name == "AISOLATE_ISSUER_URI") | .value'; }
jwks() { echo "$1" | yq -N 'select(.kind == "Deployment" and .metadata.name == "backend") | .spec.template.spec.containers[].env[]? | select(.name == "SPRING_SECURITY_OAUTH2_RESOURCESERVER_JWT_JWKSETURI") | .value'; }
[ "$(issuer "$ui")" = https://idp-ops.example.com/realms/aisolate ] || fail "the backend does not validate the operators' issuer"
[ "$(issuer "$(render_with "${ui_args[@]}" --set platform.identity.operators.issuerUri=)")" = https://idp.example.com/realms/customer ] || fail "without operators the backend does not validate the users' issuer"
users_jwks=https://idp.example.com/realms/customer/protocol/openid-connect/certs
[ -z "$(jwks "$(render_with "${ui_args[@]}" --set platform.identity.jwkSetUri=$users_jwks)")" ] || fail "with the operators' own issuer the backend takes the users' JWKS"
[ "$(jwks "$(render_with "${ui_args[@]}" --set platform.identity.operators.issuerUri= --set platform.identity.jwkSetUri=$users_jwks)")" = $users_jwks ] || fail "with a shared issuer the backend does not take its JWKS"
err=$(render_with "${ui_args[@]}" --set platform.identity.operators.egress.cidr=10.0.0.1/32 2>&1 >/dev/null) && fail "the chart rendered the operators' egress without a port"
echo "$err" | grep -q "platform.identity.operators.egress.port is required" || fail "the render failed, but not on the operators' egress port: $err"
[ "$(issuer "$full")" = https://keycloak.example.com/realms/aisolate ] || fail "the backend does not take the operators realm of the chart's Keycloak: $(issuer "$full")"
[ "$(jwks "$full")" = http://keycloak.aisolate.svc:8080/realms/aisolate/protocol/openid-connect/certs ] || fail "the backend does not fetch the operators realm's keys in-cluster: $(jwks "$full")"
named=$(render_with --values "$values/full.yaml" --set platform.identity.issuerUri=https://idp.example.com/realms/customer --set platform.identity.operators.issuerUri=https://idp-ops.example.com/realms/aisolate)
[ "$(echo "$named" | settings_identity | jq -r '.issuerUri + " " + (.jwkSetUri // "") + " " + (.egress | length | tostring)')" = "https://idp.example.com/realms/customer  0" ] || fail "a named users' provider does not win over the chart's Keycloak: $(echo "$named" | settings_identity)"
[ "$(issuer "$named") $(jwks "$named")" = "https://idp-ops.example.com/realms/aisolate " ] || fail "a named operators' provider does not win over the chart's Keycloak: $(issuer "$named") $(jwks "$named")"
echo "identity: a connector's pod exchanges at platform.identity.tokenUri; with the chart's Keycloak and no issuerUri it is the users realm's token endpoint on Keycloak's Service, with an issuerUri and none set it is empty, a set one wins"
[ "$(echo "$full" | settings_identity | jq -r '.tokenUri')" = "http://keycloak.aisolate.svc:8080/realms/acme/protocol/openid-connect/token" ] || fail "the pods do not take the in-cluster token endpoint of the chart's Keycloak: $(echo "$full" | settings_identity)"
[ "$(echo "$named" | settings_identity | jq -r '.tokenUri')" = "" ] || fail "a named users' provider takes the chart's Keycloak token endpoint: $(echo "$named" | settings_identity)"
tokened=$(render_with --values "$values/full.yaml" --set platform.identity.tokenUri=https://idp.example.com/token)
[ "$(echo "$tokened" | settings_identity | jq -r '.tokenUri')" = "https://idp.example.com/token" ] || fail "platform.identity.tokenUri does not reach the controller's settings: $(echo "$tokened" | settings_identity)"
err=$(render_with --values "$values/headless.yaml" --set platform.identity.issuerUri= 2>&1 >/dev/null) && fail "the chart rendered without any identity provider"
echo "$err" | grep -q "platform.identity.issuerUri is required" || fail "the render failed, but not on the missing identity provider: $err"

echo "Keycloak: reached by the ingress controller, the backend and the pods alone, reaches the DNS alone; a realm names no password, its redirects and its registration are the UI's and the chat's hosts; demoUsers=false imports none, nor the demo machine client"
[ "$(echo "$full" | ingress_ports keycloak)" = "8080 8080 " ] || fail "Keycloak admits more than the ingress controller and the pods on 8080: $(echo "$full" | ingress_ports keycloak)"
[ "$(echo "$full" | egress_ports keycloak)" = "53 " ] || fail "Keycloak reaches more than the DNS: $(echo "$full" | egress_ports keycloak)"
kc_from=$(echo "$full" | yq -N -o json -I0 'select(.kind == "NetworkPolicy" and .metadata.name == "keycloak") | .spec.ingress[1].from')
[ "$kc_from" = '[{"podSelector":{"matchLabels":{"app":"backend"}}},{"podSelector":{"matchExpressions":[{"key":"aisolate.dev/role","operator":"In","values":["airlock","tool-server","discovery"]}]}}]' ] || fail "Keycloak's in-cluster peers are not the backend and the airlock, tool server and discovery pods: $kc_from"
[ "$(echo "$full" | yq -N 'select(.kind == "NetworkPolicy" and .metadata.name == "backend") | .spec.egress[] | select(.ports[].port == 8080) | .to[].podSelector.matchLabels.app')" = keycloak ] || fail "the backend's policy does not reach Keycloak on 8080"
realm() { yq -N "select(.kind == \"ConfigMap\" and .metadata.name == \"keycloak-realms\") | .data[\"realm-$1.json\"]"; }
for r in operators users; do
  echo "$full" | realm $r | jq -e . >/dev/null || fail "the $r realm is not valid JSON after tpl"
  [ "$(echo "$full" | realm $r | jq -r '[.users[] | (.credentials // [])[] | .value | select(test("^\\$\\{[A-Z]+_PASSWORD\\}$") | not)] | length')" = 0 ] || fail "a user of the $r realm has a password that is not a placeholder"
done
[ "$(echo "$full" | realm users | jq -r '.clients[0].redirectUris[0] + " " + (.components["org.keycloak.services.clientregistration.policy.ClientRegistrationPolicy"][] | select(.providerId == "trusted-hosts") | .config["trusted-hosts"][0])')" = "https://chat.example.com/* chat.example.com" ] || fail "the users realm does not redirect to the chat's host or trust it for registration"
[ "$(echo "$full" | realm operators | jq -r '.clients[] | select(.clientId == "aisolate-ui") | .redirectUris[0]')" = "https://ui.example.com/*" ] || fail "aisolate-ui does not redirect to the UI's host"
quiet=$(render_with --values "$values/full.yaml" --set platform.keycloak.demoUsers=false)
[ "$(echo "$quiet" | realm operators | jq '.users | length') $(echo "$quiet" | realm users | jq '.users | length')" = "0 0" ] || fail "demoUsers=false still imports users"
echo "$quiet" | yq -N 'select(.kind == "Deployment" and .metadata.name == "keycloak") | .spec.template.spec.containers[0].env[].name' | grep -x -E 'JANE_PASSWORD|DEVELOPER_PASSWORD|REPORTING_SECRET' && fail "demoUsers=false still hands the demo passwords or the demo client's secret to the pod"
# The demo machine client, for a gateway's on-behalf-of opt-in: with the demo cast alone, confidential, a service account
# with no e-mail, the aisolate scope, its secret the Secret's (generated and kept, or the install's own), and in no
# gateway's onBehalfOf
reporting() { realm users | jq -r '.clients[] | select(.clientId == "reporting") | [.secret, .publicClient, .serviceAccountsEnabled, .standardFlowEnabled, .directAccessGrantsEnabled, (.defaultClientScopes | index("aisolate") != null)] | map(tostring) | join(" ")'; }
[ "$(echo "$full" | reporting)" = '${REPORTING_SECRET} false true false false true' ] || fail "with demoUsers the users realm lacks the demo client reporting as a confidential service account of the aisolate scope, its secret a placeholder: $(echo "$full" | reporting)"
[ "$(echo "$full" | realm users | jq -r '[.users[] | select(.serviceAccountClientId == "reporting") | .email // "none"] | join(" ")')" = none ] || fail "the demo client's service account is not imported once, with no e-mail"
kc_secret_ref() { yq -N 'select(.kind == "Deployment" and .metadata.name == "keycloak") | .spec.template.spec.containers[0].env[] | select(.name == "REPORTING_SECRET") | .valueFrom.secretKeyRef.name + "/" + .valueFrom.secretKeyRef.key'; }
[ "$(echo "$full" | kc_secret_ref)" = keycloak/reporting-secret ] || fail "the demo client's secret is not the Secret keycloak's reporting-secret: $(echo "$full" | kc_secret_ref)"
[ "$(echo "$full" | yq -N 'select(.kind == "Secret" and .metadata.name == "keycloak") | .data["reporting-secret"] != null')" = true ] || fail "the Secret keycloak does not carry reporting-secret"
[ "$(render_with --values "$values/full.yaml" --set platform.keycloak.existingSecret=keycloak-own | kc_secret_ref)" = keycloak-own/reporting-secret ] || fail "with an existing Secret the demo client's secret is not that Secret's reporting-secret"
[ "$(echo "$quiet" | realm users | jq '[.clients[] | select(.clientId == "reporting")] | length')" = 0 ] || fail "demoUsers=false still imports the demo client reporting"
# A key named onBehalfOf anywhere, YAML or JSON (escaped inside a string too); the demo client's name may say the word. Read
# from a here-string: grep -q closing a pipe early would fail echo with SIGPIPE, which pipefail reads as no match
grep -qE 'onBehalfOf\\?"?[[:space:]]*:' <<<"$full" && fail "the chart names a client in a gateway's onBehalfOf"

echo "Monitoring: the backend reads the trace store and Prometheus only when they are named, each through its peer on its port alone; the sample chat renders without the UI and reaches the DNS and the ingress controller alone"
for store in "tracing jaeger 16686" "metrics prometheus 9090"; do
  set -- $store
  name=$1 app=$2 port=$3 var=AISOLATE_$(echo "$1" | tr a-z A-Z)_QUERY_URL
  backend_env() { yq -N "select(.kind == \"Deployment\" and .metadata.name == \"backend\") | .spec.template.spec.containers[0].env[] | select(.name == \"$var\") | .value"; }
  rule() { yq -N -o json -I0 "select(.kind == \"NetworkPolicy\" and .metadata.name == \"backend\") | .spec.egress[] | select(.ports[0].port == $port)"; }
  [ "$(echo "$full" | rule | jq -c '[.to[].podSelector.matchLabels.app, (.ports | length)]')" = "[\"$app\",1]" ] || fail "the backend does not reach $name's store through its peer on its port alone"
  unnamed=$(render_with --values "$values/full.yaml" --set "platform.$name.queryUrl=")
  [ -z "$(echo "$unnamed" | backend_env)$(echo "$unnamed" | rule)" ] || fail "an empty $name.queryUrl still configures a store"
  err=$(render_with --values "$values/full.yaml" --set "platform.$name.egress=null" 2>&1 >/dev/null) && fail "a $name.queryUrl without its peer rendered"
  echo "$err" | grep -q "platform.$name.egress" || fail "a $name.queryUrl without its peer failed, but not on the peer: $err"
done
chat_alone=$(render_with --values "$values/headless.yaml" --set platform.chat.enabled=true --set "platform.chat.image.digest=$(digest f)")
[ "$(echo "$chat_alone" | count Deployment)" = 2 ] || fail "headless with the chat renders $(echo "$chat_alone" | count Deployment) Deployments, expected 2 (controller, chat)"
echo "$chat_alone" | yq -N 'select(.kind == "Deployment" and .metadata.name == "chat") | .spec.template.spec.hostAliases' | grep -v '^null$' | grep . && fail "the chat pod carries host entries nobody set"
[ "$(echo "$full" | ingress_ports chat)" = "3000 " ] || fail "the chat admits more than the ingress controller on 3000: $(echo "$full" | ingress_ports chat)"
[ "$(echo "$full" | egress_ports chat)" = "53 80 443 " ] || fail "the chat reaches more than the DNS and the ingress controller: $(echo "$full" | egress_ports chat)"
chat_peer() { yq -N -o json -I0 "select(.kind == \"NetworkPolicy\" and .metadata.name == \"chat\") | $1"; }
[ "$(echo "$full" | chat_peer '.spec.egress[] | select(.ports[].port == 443) | .to')" = "$(echo "$full" | chat_peer '.spec.ingress[0].from')" ] || fail "the chat's way out is not the ingress controller it is reached through"

echo "the AIsolate UI alone installs no chat, no Keycloak, no artifact limit, no trace store, and keeps the database on the cluster's default class; the example dashboard reads Prometheus alone"
echo "$ui" | yq -N 'select(.metadata.name == "chat" or .metadata.name == "keycloak") | .kind' | grep . && fail "headless=false installs the chat or Keycloak unasked"
[ -z "$(echo "$ui" | yq -N 'select(.kind == "Deployment" and .metadata.name == "backend") | .spec.template.spec.containers[0].env[] | select(.name == "AISOLATE_MAX_ARTIFACT_SIZE" or .name == "AISOLATE_TRACING_QUERY_URL" or .name == "AISOLATE_METRICS_QUERY_URL") | .name')" ] || fail "the backend limits artifacts or reads a store nobody named"
[ "$(echo "$ui" | yq -N 'select(.kind == "PersistentVolumeClaim" and .metadata.name == "db") | .spec.storageClassName == null')" = true ] || fail "an empty storageClass names a class instead of leaving the cluster's default"
jq -e '([.panels[].datasource.type] | unique) == ["prometheus"] and ([.templating.list[] | select(.type == "datasource") | .query] == ["prometheus"])' chart/examples/grafana-dashboard.json >/dev/null \
  || fail "chart/examples/grafana-dashboard.json reads more than Prometheus"

echo "the AIsolate UI and the chat take their addresses from the chart: the UI signs in at the issuer the backend validates the operators by, calls the backend's host and opens the chart's chat or platform.frontend.chatUrl; the chat calls the release; each may use http:// on an http:// release alone; both images are pinned on a channel release-deploy finds"
webenv() { yq -N "select(.kind == \"Deployment\" and .metadata.name == \"$1\") | .spec.template.spec.containers[0].env[]? | select(.name == \"$2\") | .value"; }
shared_issuer=$(render_with "${ui_args[@]}" --set platform.identity.operators.issuerUri=)
for doc in "$ui" "$full" "$shared_issuer"; do
  authority=$(echo "$doc" | webenv ui AISOLATE_UI_OIDC_AUTHORITY)
  [ -n "$authority" ] && [ "$authority" = "$(issuer "$doc")" ] || fail "the AIsolate UI signs in at '$authority', not at the issuer the backend validates the operators by: '$(issuer "$doc")'"
done
[ "$(echo "$ui" | webenv ui AISOLATE_UI_BACKEND_URL)" = https://api.aisolate.example.com ] || fail "the AIsolate UI does not call the backend at its host: $(echo "$ui" | webenv ui AISOLATE_UI_BACKEND_URL)"
[ "$(echo "$full" | webenv ui AISOLATE_UI_CHAT_URL)" = https://chat.example.com ] || fail "a built version's Try it does not open the chart's chat: $(echo "$full" | webenv ui AISOLATE_UI_CHAT_URL)"
[ -z "$(echo "$ui" | webenv ui AISOLATE_UI_CHAT_URL)" ] || fail "without the chat a built version's Try it opens one nobody installed: $(echo "$ui" | webenv ui AISOLATE_UI_CHAT_URL)"
chat_url=https://chat.elsewhere.example.com
for doc in "$(render_with --values "$values/full.yaml" --set platform.frontend.chatUrl=$chat_url)" "$(render_with "${ui_args[@]}" --set platform.frontend.chatUrl=$chat_url)"; do
  [ "$(echo "$doc" | webenv ui AISOLATE_UI_CHAT_URL)" = $chat_url ] || fail "platform.frontend.chatUrl does not decide where Try it opens, with the chart's chat or without it: $(echo "$doc" | webenv ui AISOLATE_UI_CHAT_URL)"
done
ui_set() { for var in OIDC_CLIENT_ID TRACE_URL DOCS_URL SOURCE_URL; do echo "$1" | webenv ui "AISOLATE_UI_$var"; done | tr '\n' ' '; }
[ "$(ui_set "$ui")" = "aisolate-ui " ] || fail "by default the AIsolate UI takes more than its client id aisolate-ui, or another: $(ui_set "$ui")"
links=$(render_with "${ui_args[@]}" --set platform.frontend.oidcClientId=aisolate-operators --set 'platform.frontend.traceUrl=https://trace.example.com/trace/{trace_id}' \
  --set platform.frontend.docsUrl=https://docs.example.com --set platform.frontend.sourceUrl=https://git.example.com/aisolate)
[ "$(ui_set "$links")" = "aisolate-operators https://trace.example.com/trace/{trace_id} https://docs.example.com https://git.example.com/aisolate " ] || fail "the AIsolate UI does not take its client id, trace viewer and Help links from platform.frontend: $(ui_set "$links")"
[ "$(echo "$full" | webenv chat AISOLATE_CHAT_RELEASE_URL)" = https://aisolate.example.com ] || fail "the chat does not call the release at platform.ingress.publicUrl: $(echo "$full" | webenv chat AISOLATE_CHAT_RELEASE_URL)"
[ -z "$(echo "$full" | webenv chat AISOLATE_CHAT_AIRLOCK_ID)" ] || fail "the chat preselects an airlock nobody named: $(echo "$full" | webenv chat AISOLATE_CHAT_AIRLOCK_ID)"
[ "$(render_with --values "$values/full.yaml" --set platform.chat.airlockId=acme-hr | webenv chat AISOLATE_CHAT_AIRLOCK_ID)" = acme-hr ] || fail "platform.chat.airlockId does not reach the chat"
plain=$(render_with --values "$values/full.yaml" --set platform.ingress.publicUrl=http://aisolate.example.com)
[ "$(echo "$plain" | webenv chat AISOLATE_CHAT_RELEASE_URL)" = http://aisolate.example.com ] || fail "the chat does not follow platform.ingress.publicUrl: $(echo "$plain" | webenv chat AISOLATE_CHAT_RELEASE_URL)"
[ "$(echo "$plain" | webenv ui AISOLATE_UI_ALLOW_HTTP) $(echo "$plain" | webenv chat AISOLATE_CHAT_ALLOW_HTTP)" = "true true" ] || fail "on an http:// release the AIsolate UI and the chat may not use http://, which they are served on"
[ -z "$(echo "$full" | webenv ui AISOLATE_UI_ALLOW_HTTP)$(echo "$full" | webenv chat AISOLATE_CHAT_ALLOW_HTTP)" ] || fail "on an https:// release the AIsolate UI or the chat may use http://"
for doc in "$full" "$plain"; do
  echo "$doc" | yq -N 'select(.kind == "Deployment" and (.metadata.name == "ui" or .metadata.name == "chat")) | .spec.template.spec.containers[0].env[]? | select(.value | tag != "!!str") | .name' | grep . && fail "the variables above are not strings: a pod's environment holds strings alone"
done
# release-deploy pins an image by its registry and repository, the four Sonatype channels counting as one: an image it does not
# find fails the whole deploy, the other images' pins included.
for image in frontend:aisolate/ui chat:aisolate/chat; do
  pinned=$(yq -N ".platform.${image%%:*}.image | .registry + \" \" + .repository" chart/values.yaml)
  grep -qE -x "docker-(public|internal|releases|internal-releases)\.sonatype\.reportix\.com ${image#*:}" <<<"$pinned" || fail "platform.${image%%:*}.image is '$pinned': release-deploy finds ${image#*:} on a Sonatype channel alone"
done

echo "the AIsolate UI's links (platform.frontend.traceUrl, chatUrl, docsUrl, sourceUrl): an http: one is refused at render on an https:// release, whose UI would refuse it at start and never become ready, and reaches the UI on an http:// release"
for key in traceUrl chatUrl docsUrl sourceUrl; do
  for scheme in http HTTP; do
    refused "platform.frontend.$key must be an https: URL on an https: release (the AIsolate UI refuses http: links there)" --values "$values/full.yaml" --set "platform.frontend.$key=$scheme://links.example.com/{trace_id}"
  done
done
# Without the slashes too: the UI's URL parser reads http:host/… as an http: URL.
refused "platform.frontend.traceUrl must be an https: URL on an https: release (the AIsolate UI refuses http: links there)" --values "$values/full.yaml" --set 'platform.frontend.traceUrl=http:links.example.com/{trace_id}'
plain_links=$(render_with --values "$values/full.yaml" --set platform.ingress.publicUrl=http://aisolate.example.com --set 'platform.frontend.traceUrl=http://trace.example.com/trace/{trace_id}' \
  --set platform.frontend.chatUrl=http://chat.elsewhere.example.com --set platform.frontend.docsUrl=http://docs.example.com --set platform.frontend.sourceUrl=http://git.example.com/aisolate)
[ "$(ui_set "$plain_links")$(echo "$plain_links" | webenv ui AISOLATE_UI_CHAT_URL)" = "aisolate-ui http://trace.example.com/trace/{trace_id} http://docs.example.com http://git.example.com/aisolate http://chat.elsewhere.example.com" ] \
  || fail "on an http:// release the AIsolate UI does not take http:// links: $(ui_set "$plain_links")$(echo "$plain_links" | webenv ui AISOLATE_UI_CHAT_URL)"

echo "the airlock pods' browser origins: platform.airlock.corsAllowedOrigins as set without the chat; with it, its entries in their order and the chat's origin on the release's scheme last, once"
# The chat's page calls discovery, /v1/airlocks and each airlock's endpoint from its own origin: an install that sets only the
# hosts must answer it, and an installer who listed it already must not get it twice.
origins() { settings | yq -N '.aisolate.controller.corsAllowedOrigins'; }
listed=' https://chat.example.com , https://a.example.com,'
printf 'platform:\n  airlock:\n    corsAllowedOrigins: "%s"\n' "$listed" > "$TMPDIR_INV/listed.yaml"
printf 'platform:\n  airlock:\n    corsAllowedOrigins: https://a.example.com\n' > "$TMPDIR_INV/other.yaml"
[ "$(echo "$prod" | origins)" = "" ] || fail "without the chat the airlock pods answer origins nobody listed: '$(echo "$prod" | origins)'"
o=$(render_with --values "$values/headless.yaml" --values "$TMPDIR_INV/listed.yaml" | origins)
[ "$o" = "$listed" ] || fail "without the chat the airlock pods do not answer platform.airlock.corsAllowedOrigins as set: '$o'"
[ "$(echo "$full" | origins)" = https://chat.example.com ] || fail "the airlock pods do not answer the chart's chat: '$(echo "$full" | origins)'"
[ "$(echo "$chat_alone" | origins)" = https://chat.aisolate.example.com ] || fail "without the UI the airlock pods do not answer the chart's chat: '$(echo "$chat_alone" | origins)'"
[ "$(echo "$plain" | origins)" = http://chat.example.com ] || fail "on an http:// release the airlock pods do not answer the chat on http://: '$(echo "$plain" | origins)'"
o=$(render_with --values "$values/full.yaml" --values "$TMPDIR_INV/other.yaml" | origins)
[ "$o" = https://a.example.com,https://chat.example.com ] || fail "the chat's origin does not follow the listed ones: '$o'"
o=$(render_with --values "$values/full.yaml" --values "$TMPDIR_INV/listed.yaml" | origins)
[ "$o" = https://chat.example.com,https://a.example.com ] || fail "a listed chat's origin comes twice, or a listed one is lost or moved: '$o'"

echo "images: a digest that is not sha256: and 64 hex digits, a tag without allowTags and an open or half-named egress peer are refused; global.imageRegistry reaches every image"
err=$(render_with --values "$values/headless.yaml" --set platform.controller.image.digest=sha256:aa 2>&1 >/dev/null) && fail "the chart rendered a short digest"
echo "$err" | grep -q "is not sha256: and 64 hex digits" || fail "the render failed, but not on the digest format: $err"
# allowTags is on by default (tag pins); off, a cleared digest is refused.
err=$(render_with --values "$values/headless.yaml" --set allowTags=false --set platform.controller.image.digest= 2>&1 >/dev/null) && fail "the chart rendered the controller with its digest cleared"
echo "$err" | grep -q "aisolate/controller needs a digest" || fail "the render failed, but not on the controller's cleared digest: $err"
err=$(render_with "${ui_args[@]}" --set allowTags=false --set platform.backend.image.digest= 2>&1 >/dev/null) && fail "the AIsolate UI rendered the backend with its digest cleared"
echo "$err" | grep -q "aisolate/backend needs a digest" || fail "the AIsolate UI's render failed, but not on the backend's cleared digest: $err"
err=$(render_with --values "$values/headless.yaml" --set 'platform.egress.hosts.db\.example\.com.cidr=0.0.0.0/0' --set 'platform.egress.hosts.db\.example\.com.port=5432' 2>&1 >/dev/null) && fail "the chart rendered a 0.0.0.0/0 peer"
echo "$err" | grep -q "too wide" || fail "the render failed, but not on the cidr width: $err"
err=$(render_with --values "$values/headless.yaml" --set 'platform.egress.hosts.db\.example\.com.cidr=10.0.0.1/32' 2>&1 >/dev/null) && fail "the chart rendered a peer without a port"
echo "$err" | grep -q "port is required" || fail "the render failed, but not on the port: $err"
err=$(render_with --values "$values/headless.yaml" --set 'platform.egress.hosts.db\.example\.com.cidr=10.0.0.1/32' --set 'platform.egress.hosts.db\.example\.com.port=5432' --set 'platform.egress.hosts.db\.example\.com.podSelector.app=db' 2>&1 >/dev/null) && fail "the chart rendered a cidr next to selectors"
echo "$err" | grep -q "not both" || fail "the render failed, but not on cidr-or-selectors: $err"
registry=$(render_with --values "$values/full.yaml" --set global.imageRegistry=registry.example.com)
echo "$registry" | yq -N 'select(.kind == "Deployment" or .kind == "Pod") | (.spec.template.spec // .spec) | (.containers[], .initContainers[]?) | .image' | grep -v '^registry.example.com/' && fail "the images above ignore global.imageRegistry"
echo "$registry" | settings | yq -N '.aisolate.controller.images | (.airlock, .toolServer, .airlockPython, .toolServerPython)' | grep -v '^registry.example.com/' && fail "the pod images the controller renders ignore global.imageRegistry"

echo "platform.llms.bedrock.crossRegion reaches the controller's settings (any by default) and anything but any, geography or none is refused"
[ "$(echo "$prod" | settings | yq -N '.aisolate.controller.llms.bedrock.crossRegion')" = any ] || fail "the settings do not default the Bedrock cross-region setting to any"
geo=$(render_with --values "$values/headless.yaml" --set platform.llms.bedrock.crossRegion=geography)
[ "$(echo "$geo" | settings | yq -N '.aisolate.controller.llms.bedrock.crossRegion')" = geography ] || fail "platform.llms.bedrock.crossRegion=geography does not reach the settings"
err=$(render_with --values "$values/headless.yaml" --set platform.llms.bedrock.crossRegion=eu 2>&1 >/dev/null) && fail "the chart rendered platform.llms.bedrock.crossRegion=eu"
echo "$err" | grep -q "platform.llms.bedrock.crossRegion must be any, geography or none" || fail "the render failed, but not on the Bedrock cross-region setting: $err"
err=$(render_with --values "$values/headless.yaml" --set-string platform.llms.bedrock.crossRegion= 2>&1 >/dev/null) && fail "the chart rendered platform.llms.bedrock.crossRegion=(blank)"
echo "$err" | grep -q "platform.llms.bedrock.crossRegion must be any, geography or none" || fail "the render failed, but not on the Bedrock cross-region setting: $err"
err=$(render_with --values "$values/headless.yaml" --set-string platform.llms.bedrock.crossRegion=Any 2>&1 >/dev/null) && fail "the chart rendered platform.llms.bedrock.crossRegion=Any"
echo "$err" | grep -q "platform.llms.bedrock.crossRegion must be any, geography or none" || fail "the render failed, but not on the Bedrock cross-region setting: $err"

echo "platform.audit.text reaches the backend and the controller's settings (sealed by default), Helm's notes carry the notice on clear alone, and anything but sealed or clear is refused, headless too"
audit_text() { echo "$1" | yq -N 'select(.kind == "Deployment" and .metadata.name == "backend") | .spec.template.spec.containers[].env[]? | select(.name == "AISOLATE_AUDIT_TEXT") | .value'; }
# helm template prints no notes; a client-side dry run does, and reaches no cluster.
notes() { helm install t chart --namespace aisolate --dry-run=client --values "$TEST_DIR/digests.yaml" "$@" | sed -n '/^NOTES:/,$p'; }
notice="This install does not seal audit text. Every question, answer and tool argument is kept in clear, and the admin, the auditors and each space's developers read it. Use it for development only."
[ "$(audit_text "$full")" = sealed ] || fail "the backend does not default AISOLATE_AUDIT_TEXT to sealed: $(audit_text "$full")"
[ "$(echo "$full" | settings | yq -N '.aisolate.controller.audit.text')" = sealed ] || fail "the controller's settings do not default audit.text to sealed"
[ "$(echo "$prod" | settings | yq -N '.aisolate.controller.audit.text')" = sealed ] || fail "headless's settings do not default audit.text to sealed"
notes --values "$values/full.yaml" | grep -F -- "$notice" && fail "Helm's notes carry the clear notice on a sealing install"
clear_full=$(render_with --values "$values/full.yaml" --set platform.audit.text=clear)
[ "$(audit_text "$clear_full")" = clear ] || fail "platform.audit.text=clear does not reach the backend: $(audit_text "$clear_full")"
[ "$(echo "$clear_full" | settings | yq -N '.aisolate.controller.audit.text')" = clear ] || fail "platform.audit.text=clear does not reach the controller's settings"
[ "$(render_with --values "$values/headless.yaml" --set platform.audit.text=clear | settings | yq -N '.aisolate.controller.audit.text')" = clear ] || fail "platform.audit.text=clear does not reach headless's settings"
notes --values "$values/full.yaml" --set platform.audit.text=clear | grep -F -- "$notice" >/dev/null || fail "Helm's notes lack the notice on a clear install"
notes --values "$values/headless.yaml" --set platform.audit.text=clear | grep -F -- "$notice" >/dev/null || fail "Helm's notes lack the notice on a clear headless install"
# The schema admits any string: the template's message is the refusal, with the schema and without it, and shows no value.
for bad in plain Clear CLEAR " clear" ""; do
  for values_file in full headless; do
    err=$(render_with --values "$values/$values_file.yaml" --set-string "platform.audit.text=$bad" 2>&1 >/dev/null) && fail "the chart rendered platform.audit.text='$bad' ($values_file)"
    case "$err" in *"platform.audit.text must be sealed or clear"*) ;; *) fail "platform.audit.text='$bad' was refused, but not by the template's message: $err" ;; esac
  done
done
refused "platform.audit.text must be sealed or clear" --values "$values/full.yaml" --set platform.audit.text=plain --skip-schema-validation
refused "platform.audit.text must be sealed or clear" --values "$values/full.yaml" --set-json platform.audit.text=true --skip-schema-validation
err=$(render_with --values "$values/full.yaml" --set-string platform.audit.text=plain 2>&1 >/dev/null) && fail "the chart rendered platform.audit.text=plain"
case "$err" in *plain*) fail "the refusal of platform.audit.text=plain shows the value: $err" ;; esac
# The notice stands apart: a blank line after it, before the status line.
[ -z "$(notes --values "$values/full.yaml" --set platform.audit.text=clear | grep -A1 -F -- "WARNING: $notice" | sed -n 2p)" ] \
  || fail "Helm's notes run the clear notice into the next line"

echo "conversations: the backend carries the five bounds at the values' defaults and the users' identity provider the pods are given, also beside an operators' provider of its own; the controller's settings name the backend's conversation endpoint on the ingest port with the UI alone"
backend_var() { yq -N 'select(.kind == "Deployment" and .metadata.name == "backend") | .spec.template.spec.containers[].env[] | select(.name == "'"$1"'") | .value'; }
bounds=$(echo "$ui" | yq -N 'select(.kind == "Deployment" and .metadata.name == "backend") | .spec.template.spec.containers[].env[] | select(.name | test("^AISOLATE_CONVERSATIONS_")) | .name + "=" + .value' | sort | tr '\n' ' ')
[ "$bounds" = "AISOLATE_CONVERSATIONS_MAX_ANSWER_BYTES=262144 AISOLATE_CONVERSATIONS_MAX_EXCHANGES=200 AISOLATE_CONVERSATIONS_MAX_PER_PERSON=500 AISOLATE_CONVERSATIONS_MAX_RETENTION_DAYS=90 AISOLATE_CONVERSATIONS_RETENTION_DAYS=30 " ] || fail "the backend does not carry the five conversation bounds at their defaults: $bounds"
# A person's token is the users' identity provider's: the backend checks it against the issuer and the keys the pods admit it
# by, never the operators'. ui and named give the operators an issuer of their own.
users_keys=$(render_with "${ui_args[@]}" --set platform.identity.jwkSetUri=$users_jwks)
for doc in "$full" "$ui" "$named" "$users_keys"; do
  pods=$(echo "$doc" | settings_identity | jq -r '.issuerUri + " " + (.jwkSetUri // "")')
  checked="$(echo "$doc" | backend_var AISOLATE_USERS_ISSUER_URI) $(echo "$doc" | backend_var AISOLATE_USERS_JWK_SET_URI)"
  [ "$checked" = "$pods" ] || fail "the backend checks a person's token against '$checked', not the users' identity provider the pods are given: '$pods'"
done
[ "$(echo "$ui" | backend_var AISOLATE_USERS_ISSUER_URI) $(echo "$users_keys" | backend_var AISOLATE_USERS_JWK_SET_URI)" = "https://idp.example.com/realms/customer $users_jwks" ] \
  || fail "beside the operators' own issuer the backend does not check a person's token against the users' issuer and keys"
conversations_url() { settings | yq -N '.aisolate.controller.conversations.url'; }
[ "$(echo "$full" | conversations_url)" = "http://backend.aisolate.svc:8085/v1/conversations" ] || fail "headless=false does not point the airlock pods at the backend's conversations on its ingest port: $(echo "$full" | conversations_url)"
elsewhere=$(helm template t chart --namespace elsewhere --values "$TEST_DIR/digests.yaml" "${ui_args[@]}" | conversations_url)
[ "$elsewhere" = "http://backend.elsewhere.svc:8085/v1/conversations" ] || fail "the conversation endpoint does not follow the release's namespace: $elsewhere"
[ "$(echo "$prod" | conversations_url)" = "" ] || fail "headless points the airlock pods at conversations a backend it has not would keep: $(echo "$prod" | conversations_url)"

echo "the backend reaches the users' identity provider by the pods' own peer on its port alone, once when it is the operators' too, by HTTPS to a public address when it has none, and headless not at all; that peer and the bounds reach no other policy"
backend_egress() { yq -N -o json -I0 'select(.kind == "NetworkPolicy" and .metadata.name == "backend") | .spec.egress[]' | jq -S -c .; }
users_peer=(--set 'platform.identity.egress.namespaceSelector.kubernetes\.io/metadata\.name=idp' --set platform.identity.egress.podSelector.app=users-idp --set platform.identity.egress.port=9443)
operators_peer=(--set platform.identity.operators.egress.cidr=10.1.2.3/32 --set platform.identity.operators.egress.port=8444)
users_rule='{"ports":[{"port":9443,"protocol":"TCP"}],"to":[{"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"idp"}},"podSelector":{"matchLabels":{"app":"users-idp"}}}]}'
operators_rule='{"ports":[{"port":8444,"protocol":"TCP"}],"to":[{"ipBlock":{"cidr":"10.1.2.3/32"}}]}'
# Two providers, each in the cluster with a peer of its own: a rule to each, on its port, and no public address.
apart=$(render_with "${ui_args[@]}" "${users_peer[@]}" "${operators_peer[@]}" --set platform.conversations.maxExchanges=7) || fail "two identity providers with a peer each do not render"
[ "$(echo "$apart" | backend_egress | grep -c -x -F "$users_rule")" = 1 ] || fail "the backend does not reach the users' identity provider once, by the pods' peer on its port alone: $(echo "$apart" | backend_egress)"
[ "$(echo "$apart" | backend_egress | grep -c -x -F "$operators_rule")" = 1 ] || fail "the backend does not reach the operators' identity provider once, by its peer on its port alone: $(echo "$apart" | backend_egress)"
[ -z "$(echo "$apart" | public_rule backend)" ] || fail "with both identity providers in the cluster the backend still reaches public addresses"
[ "$(echo "$apart" | backend_egress | grep -c .)" = 5 ] || fail "the backend reaches more than the DNS, its database, the two identity providers and the API server: $(echo "$apart" | backend_egress)"
# One provider for both: the operators' peer falls back to the users' (shared), names the same peer (same), or both are the
# chart's Keycloak (full). The rule is there once.
shared=$(render_with "${ui_args[@]}" "${users_peer[@]}")
same=$(render_with "${ui_args[@]}" "${users_peer[@]}" --set 'platform.identity.operators.egress.namespaceSelector.kubernetes\.io/metadata\.name=idp' --set platform.identity.operators.egress.podSelector.app=users-idp --set platform.identity.operators.egress.port=9443)
for doc in "$shared" "$same"; do
  [ "$(echo "$doc" | backend_egress | grep -c -x -F "$users_rule") $(echo "$doc" | backend_egress | grep -c .)" = "1 4" ] || fail "one identity provider for both is not one rule beside the DNS, the database and the API server: $(echo "$doc" | backend_egress)"
done
[ "$(echo "$full" | backend_egress | grep -c '"app":"keycloak"')" = 1 ] || fail "the chart's Keycloak, both providers' peer, is not one rule on the backend"
# The users' provider outside the cluster has no peer: HTTPS to a public address, once, beside the operators' own peer; with
# both outside, the one public rule serves both (the peers check above, on ui).
users_outside=$(render_with "${ui_args[@]}" "${operators_peer[@]}")
[ "$(echo "$users_outside" | public_rule backend)" = "$public" ] || fail "with the operators' provider in the cluster the backend reaches the users' outside it not by HTTPS to a public address alone, once: $(echo "$users_outside" | public_rule backend)"
[ "$(echo "$users_outside" | backend_egress | grep -c -x -F "$operators_rule") $(echo "$users_outside" | backend_egress | grep -c .)" = "1 5" ] || fail "the users' provider outside the cluster adds more than the public rule: $(echo "$users_outside" | backend_egress)"
echo "$prod" | yq -N 'select(.metadata.name == "backend") | .kind' | grep . && fail "headless renders a backend"
others() { yq -N -o json -I0 'select(.kind == "NetworkPolicy" and .metadata.name != "backend")' | jq -S -c .; }
[ "$(echo "$apart" | others)" = "$(echo "$ui" | others)" ] || fail "the identity providers' peers or the conversation bounds reach a NetworkPolicy beside the backend's"
# ui renders neither the chart's Keycloak nor the chat nor the egress proxy: the same comparison on full covers their policies,
# Keycloak's the likeliest to take an identity provider's peer.
full_apart=$(render_with --values "$values/full.yaml" "${users_peer[@]}" "${operators_peer[@]}" --set platform.conversations.maxExchanges=7) || fail "everything on, with a peer for each identity provider, does not render"
[ "$(echo "$full_apart" | others)" = "$(echo "$full" | others)" ] || fail "the identity providers' peers or the conversation bounds reach a NetworkPolicy beside the backend's, everything on"

echo "builders: the backend carries the four builder limits, at the values' defaults"
limits=$(echo "$ui" | yq -N 'select(.kind == "Deployment" and .metadata.name == "backend") | .spec.template.spec.containers[].env[] | select(.name | test("^AISOLATE_BUILDER_")) | .name + "=" + .value' | sort | tr '\n' ' ')
[ "$limits" = "AISOLATE_BUILDER_IDLE_DAYS=7 AISOLATE_BUILDER_MAX_DRAFTS=3 AISOLATE_BUILDER_MAX_PROMPT_CHARS=8000 AISOLATE_BUILDER_MAX_PUBLISHED=20 " ] || fail "the backend does not carry the four builder limits at their defaults: $limits"

echo "the backend's whole numbers, the builder limits and the conversation bounds: one that is not a whole number from 1 to 2147483647 is refused; a large one renders whole"
whole="builder.maxDrafts builder.maxPublished builder.idleDays builder.maxPromptChars conversations.retentionDays conversations.maxRetentionDays conversations.maxExchanges conversations.maxPerPerson"
for key in $whole; do
  for bad in 0 -1 2.5 2147483648 1e20; do
    printf 'platform:\n  %s:\n    %s: %s\n' "${key%%.*}" "${key#*.}" "$bad" > "$TMPDIR_INV/whole.yaml"
    err=$(render_with "${ui_args[@]}" --values "$TMPDIR_INV/whole.yaml" 2>&1 >/dev/null) && fail "the chart rendered platform.$key=$bad"
    echo "$err" | grep -q "platform.$key must be a whole number from 1 to 2147483647" || fail "the render failed, but not on platform.$key: $err"
  done
done
for key in $whole; do
  var=AISOLATE_$(echo "$key" | sed 's/\./_/; s/[A-Z]/_&/g' | tr a-z A-Z)
  printf 'platform:\n  %s:\n    %s: 2147483647\n' "${key%%.*}" "${key#*.}" > "$TMPDIR_INV/whole.yaml"
  [ "$(render_with "${ui_args[@]}" --values "$TMPDIR_INV/whole.yaml" | backend_var "$var")" = 2147483647 ] || fail "$key of 2147483647 from a values file does not render as $var=2147483647"
  err=$(render_with "${ui_args[@]}" --set platform.$key=0 2>&1 >/dev/null) && fail "the chart rendered platform.$key=0 given by --set"
  echo "$err" | grep -q "platform.$key must be a whole number from 1 to 2147483647" || fail "the render failed, but not on platform.$key: $err"
  [ "$(render_with "${ui_args[@]}" --set platform.$key=5 | backend_var "$var")" = 5 ] || fail "platform.$key=5 given by --set does not render as $var=5"
done

echo "conversations.maxAnswerBytes: the backend carries it at the value's default and at one set; 0 and 16777217 are refused, 16777216 renders whole"
[ "$(echo "$ui" | backend_var AISOLATE_CONVERSATIONS_MAX_ANSWER_BYTES)" = 262144 ] || fail "the backend does not carry AISOLATE_CONVERSATIONS_MAX_ANSWER_BYTES=262144 by default"
[ "$(render_with "${ui_args[@]}" --set platform.conversations.maxAnswerBytes=5 | backend_var AISOLATE_CONVERSATIONS_MAX_ANSWER_BYTES)" = 5 ] || fail "platform.conversations.maxAnswerBytes=5 does not render as AISOLATE_CONVERSATIONS_MAX_ANSWER_BYTES=5"
[ "$(render_with "${ui_args[@]}" --set platform.conversations.maxAnswerBytes=16777216 | backend_var AISOLATE_CONVERSATIONS_MAX_ANSWER_BYTES)" = 16777216 ] || fail "platform.conversations.maxAnswerBytes=16777216 does not render whole"
# A value from a values file is a float64, as operators set values: it must still render whole, not as 1.6777216e+07.
printf 'platform:\n  conversations:\n    maxAnswerBytes: 16777216\n' > "$TMPDIR_INV/answer.yaml"
[ "$(render_with "${ui_args[@]}" --values "$TMPDIR_INV/answer.yaml" | backend_var AISOLATE_CONVERSATIONS_MAX_ANSWER_BYTES)" = 16777216 ] || fail "platform.conversations.maxAnswerBytes of 16777216 from a values file does not render as AISOLATE_CONVERSATIONS_MAX_ANSWER_BYTES=16777216"
for bad in 0 -1 2.5 16777217 1e20; do
  printf 'platform:\n  conversations:\n    maxAnswerBytes: %s\n' "$bad" > "$TMPDIR_INV/answer.yaml"
  err=$(render_with "${ui_args[@]}" --values "$TMPDIR_INV/answer.yaml" 2>&1 >/dev/null) && fail "the chart rendered platform.conversations.maxAnswerBytes=$bad"
  echo "$err" | grep -q "platform.conversations.maxAnswerBytes must be a whole number from 1 to 16777216" || fail "the render failed, but not on platform.conversations.maxAnswerBytes=$bad: $err"
done

echo "tools: the controller's settings carry platform.tools.callsPerMinute at its default; one that is not a whole number, is below 1 or below platform.airlock.replicas is refused with the controller's own words"
[ "$(echo "$prod" | settings | yq -N '.aisolate.controller.tools.callsPerMinute')" = 30 ] || fail "the controller's settings do not carry tools.callsPerMinute at 30: $(echo "$prod" | settings | yq -N '.aisolate.controller.tools')"
[ "$(render_with --values "$values/headless.yaml" --set platform.tools.callsPerMinute=7 | settings | yq -N '.aisolate.controller.tools.callsPerMinute')" = 7 ] || fail "platform.tools.callsPerMinute=7 does not reach the controller's settings"
refuse() { # the message the render must carry, then the render's arguments (--set, --values)
  local want=$1; shift
  err=$(render_with --values "$values/headless.yaml" "$@" 2>&1 >/dev/null) && fail "the chart rendered $*"
  echo "$err" | grep -qF "$want" || fail "the render of $* failed, but not with '$want': $err"
}
refuse "platform.tools.callsPerMinute is at least 1, not 0" --set platform.tools.callsPerMinute=0
refuse "platform.tools.callsPerMinute is at least 1, not -3" --set platform.tools.callsPerMinute=-3
refuse "platform.tools.callsPerMinute is at least platform.airlock.replicas, 3, not 2" --set platform.airlock.replicas=3 --set platform.tools.callsPerMinute=2
# --set reads 2.5 as a string, which the schema refuses; a values file gives the float the template must refuse itself
printf 'platform:\n  tools:\n    callsPerMinute: 2.5\n' > "$TMPDIR_INV/tools.yaml"
refuse "platform.tools.callsPerMinute must be a whole number from 1 to 2147483647" --values "$TMPDIR_INV/tools.yaml"
printf 'platform:\n  tools:\n    callsPerMinute: 2147483648\n' > "$TMPDIR_INV/tools.yaml"
refuse "platform.tools.callsPerMinute must be a whole number from 1 to 2147483647" --values "$TMPDIR_INV/tools.yaml"
refuse "/platform/tools/callsPerMinute" --set platform.tools.callsPerMinute=many
[ "$(render_with --values "$values/headless.yaml" --set platform.airlock.replicas=3 --set platform.tools.callsPerMinute=3 | settings | yq -N '.aisolate.controller.tools.callsPerMinute')" = 3 ] || fail "a limit equal to platform.airlock.replicas is refused"

echo "lending: the controller's settings and the backend carry platform.lending.maxAirlocks at its default; one that is not a whole number from 1 to 2147483647 is refused, below 1 with the controller's own words"
lend3=$(render_with --values "$values/full.yaml" --set platform.lending.maxAirlocks=3)
# The backend holds the limit the controller does: a drift between them fails here.
[ "$(echo "$full" | backend_var AISOLATE_LENDING_MAX_AIRLOCKS)" = 8 ] && [ "$(echo "$full" | settings | yq '.aisolate.controller.lending.maxAirlocks')" = 8 ] || fail "the backend does not carry platform.lending.maxAirlocks (8 by default) as the controller does"
[ "$(echo "$lend3" | backend_var AISOLATE_LENDING_MAX_AIRLOCKS)" = 3 ] && [ "$(echo "$lend3" | settings | yq '.aisolate.controller.lending.maxAirlocks')" = 3 ] || fail "platform.lending.maxAirlocks=3 does not reach the controller and the backend as 3"
[ "$(echo "$prod" | settings | yq -N '.aisolate.controller.lending.maxAirlocks')" = 8 ] || fail "the controller's settings do not carry lending.maxAirlocks at 8: $(echo "$prod" | settings | yq -N '.aisolate.controller.lending')"
[ "$(render_with --values "$values/headless.yaml" --set platform.lending.maxAirlocks=3 | settings | yq -N '.aisolate.controller.lending.maxAirlocks')" = 3 ] || fail "platform.lending.maxAirlocks=3 does not reach the controller's settings"
refuse "platform.lending.maxAirlocks is at least 1, not 0" --set platform.lending.maxAirlocks=0
refuse "platform.lending.maxAirlocks is at least 1, not -3" --set platform.lending.maxAirlocks=-3
printf 'platform:\n  lending:\n    maxAirlocks: 2.5\n' > "$TMPDIR_INV/lending.yaml"
refuse "platform.lending.maxAirlocks must be a whole number from 1 to 2147483647" --values "$TMPDIR_INV/lending.yaml"
printf 'platform:\n  lending:\n    maxAirlocks: 2147483648\n' > "$TMPDIR_INV/lending.yaml"
refuse "platform.lending.maxAirlocks must be a whole number from 1 to 2147483647" --values "$TMPDIR_INV/lending.yaml"
refuse "/platform/lending/maxAirlocks" --set platform.lending.maxAirlocks=many

echo "connectors: the controller's settings carry platform.connectors.maxAnswerBytes at 262144 by default and as set; one that is not a whole number from 1 to 2147483647 is refused, below 1 with the controller's own words"
[ "$(echo "$prod" | settings | yq -N '.aisolate.controller.connectors.maxAnswerBytes')" = 262144 ] || fail "the controller's settings do not carry connectors.maxAnswerBytes at 262144: $(echo "$prod" | settings | yq -N '.aisolate.controller.connectors')"
[ "$(render_with --values "$values/headless.yaml" --set platform.connectors.maxAnswerBytes=1024 | settings | yq -N '.aisolate.controller.connectors.maxAnswerBytes')" = 1024 ] || fail "platform.connectors.maxAnswerBytes=1024 does not reach the controller's settings"
refuse "platform.connectors.maxAnswerBytes is at least 1, not 0" --set platform.connectors.maxAnswerBytes=0
refuse "platform.connectors.maxAnswerBytes is at least 1, not -3" --set platform.connectors.maxAnswerBytes=-3
printf 'platform:\n  connectors:\n    maxAnswerBytes: 2.5\n' > "$TMPDIR_INV/connectors.yaml"
refuse "platform.connectors.maxAnswerBytes must be a whole number from 1 to 2147483647" --values "$TMPDIR_INV/connectors.yaml"
printf 'platform:\n  connectors:\n    maxAnswerBytes: 2147483648\n' > "$TMPDIR_INV/connectors.yaml"
refuse "platform.connectors.maxAnswerBytes must be a whole number from 1 to 2147483647" --values "$TMPDIR_INV/connectors.yaml"
refuse "/platform/connectors/maxAnswerBytes" --set platform.connectors.maxAnswerBytes=many

echo "helm test: the lending port of a Service named in test.lendingServices is probed and any HTTP answer, a 404 included, fails the probe; with the default none is probed"
test_script() { yq -N 'select(.kind == "Pod" and .metadata.name == "aisolate-test-reachability") | .spec.containers[0].args[0]'; }
# Here-strings: grep -q closing a pipe early would fail echo with SIGPIPE, which pipefail reads as no match
default_script=$(echo "$prod" | test_script)
grep -qF '/lending/mcp' <<<"$default_script" && fail "the helm test probes a lending port nobody named in test.lendingServices"
lending_script=$(render_with --values "$values/headless.yaml" --set 'test.lendingServices={hr-hr-contracts-v2-airlock}' | test_script)
grep -qE '^ *for svc in hr-hr-contracts-v2-airlock ;' <<<"$lending_script" || fail "the helm test does not loop over the Service named in test.lendingServices: $lending_script"
lending_probe=$(grep -F '/lending/mcp' <<<"$lending_script" || true)
# curl exits 0 on any answer unless told to fail on an HTTP error (-f, --fail): a 404 from the port must still fail the probe
grep -qE -- ' (-[a-zA-Z]*f[a-zA-Z]*|--fail[a-z-]*) ' <<<"$lending_probe" && fail "the lending probe lets an HTTP error answer pass: $lending_probe"
# What the probe does is run, not read: the rendered script under a stub curl and getent first on PATH. curl exits 0 when the
# port answers (any status) and 28 when nothing answers in time, as the real one; the ingress answers 401, every other URL
# gets no answer.
stubs=$TMPDIR_INV/stubs; mkdir -p "$stubs"
printf '#!/bin/sh\necho "$*" >> "$STUB_LOG"\ncase "$*" in */v1/airlocks*) printf 401; exit 0 ;; *:8082/lending/mcp*) exit "${STUB_CURL_LENDING:-28}" ;; esac\nexit 28\n' > "$stubs/curl"
printf '#!/bin/sh\nexit "${STUB_GETENT:-0}"\n' > "$stubs/getent"
chmod +x "$stubs/curl" "$stubs/getent"
run_test_script() { # STUB_CURL_LENDING, STUB_GETENT; sets probe_rc and probe_out
  : > "$TMPDIR_INV/curl.log"
  probe_rc=0
  probe_out=$(PATH="$stubs:$PATH" STUB_LOG="$TMPDIR_INV/curl.log" STUB_CURL_LENDING=$1 STUB_GETENT=$2 /bin/sh -ec "$lending_script" 2>&1) || probe_rc=$?
}
run_test_script 0 0
[ "$probe_rc" != 0 ] && grep -qF 'FAIL: hr-hr-contracts-v2-airlock answered on its lending port' <<<"$probe_out" || fail "a lending port that answers does not fail the helm test (exit $probe_rc): $probe_out"
[ "$(grep -c 'lending/mcp' "$TMPDIR_INV/curl.log")" = 1 ] && grep -F 'lending/mcp' "$TMPDIR_INV/curl.log" | grep -qE -- '--max-time 5 http://hr-hr-contracts-v2-airlock:8082/lending/mcp$' || fail "the lending probe is not one curl of http://hr-hr-contracts-v2-airlock:8082/lending/mcp within 5 seconds: $(cat "$TMPDIR_INV/curl.log")"
run_test_script 28 0
[ "$probe_rc" = 0 ] && grep -qF 'ok: lending port of hr-hr-contracts-v2-airlock unreachable' <<<"$probe_out" || fail "a lending port that does not answer does not pass the helm test (exit $probe_rc): $probe_out"
run_test_script 0 2
[ "$probe_rc" = 0 ] && grep -qF 'skipped: hr-hr-contracts-v2-airlock not present' <<<"$probe_out" || fail "a lending Service that does not resolve is not skipped (exit $probe_rc): $probe_out"
grep -qF 'lending/mcp' "$TMPDIR_INV/curl.log" && fail "a lending Service that does not resolve is probed all the same"

echo "render checks passed"
