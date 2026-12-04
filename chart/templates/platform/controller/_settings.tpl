{{/* What the chart decided at install time and no document carries: the controller renders with it. The file
     /etc/aisolate/settings.yaml, carried by the controller's pod template (aisolate.dev/settings), never a ConfigMap:
     nobody who may write ConfigMaps rewrites it. */}}
{{/* A whole number from min to 2147483647, printed as an integer: the controller and the backend bind it into a long or an int
     and do not start below the bound, so a render says so first. A values file gives a float64, checked whole before it is
     printed (1e+06 would not bind). Called with a dict of name, value and min. */}}
{{- define "aisolate.gatewayLimit" -}}
{{- $v := .value }}
{{- $inRange := and (has (kindOf $v) (list "int64" "float64")) (ge (float64 $v) (float64 .min)) (le (float64 $v) 2147483647.0) }}
{{- if not (and $inRange (eq (floor (float64 $v)) (float64 $v))) }}{{ fail (printf "%s must be a whole number from %d to 2147483647" .name (int64 .min)) }}{{ end -}}
{{ $v | int64 }}
{{- end }}
{{- define "aisolate.controllerSettings" -}}
{{- /* Every peer the pods reach names its port; ingressFrom reaches the pods' own. */ -}}
{{- with .Values.platform.identity.egress }}{{ $_ := required "platform.identity.egress.port is required" .port }}{{ end -}}
{{- with .Values.platform.egress.dns }}{{ $_ := required "platform.egress.dns.port is required" .port }}{{ end -}}
{{- range $host, $peer := .Values.platform.egress.hosts }}{{ $_ := required (printf "platform.egress.hosts.%s.port is required" $host) $peer.port }}{{ end -}}
{{- if not (has .Values.platform.llms.bedrock.crossRegion (list "any" "geography" "none")) }}{{ fail "platform.llms.bedrock.crossRegion must be any, geography or none" }}{{ end -}}
aisolate:
  controller:
    namespace: {{ .Release.Namespace }}
    ingress:
      host: {{ .Values.platform.ingress.host | quote }}
      className: {{ .Values.platform.ingress.className | quote }}
      publicUrl: {{ .Values.platform.ingress.publicUrl | quote }}
    images:
      airlock: {{ include "aisolate.image" (dict "imageRoot" .Values.platform.airlock.image "context" $) }}
      toolServer: {{ include "aisolate.image" (dict "imageRoot" .Values.platform.toolServer.image "context" $) }}
      airlockPython: {{ include "aisolate.image" (dict "imageRoot" .Values.platform.airlockPython.image "context" $) }}
      toolServerPython: {{ include "aisolate.image" (dict "imageRoot" .Values.platform.toolServerPython.image "context" $) }}
      pullPolicy: {{ .Values.platform.airlock.image.pullPolicy }}
      allowTags: {{ .Values.allowTags }}
    identity:
      issuerUri: {{ include "aisolate.identity.issuerUri" . | quote }}
      jwkSetUri: {{ include "aisolate.identity.jwkSetUri" . | quote }}
      rolesClaim: {{ .Values.platform.identity.rolesClaim | quote }}
      egress:
{{ include "aisolate.peer" (include "aisolate.identity.egress" . | fromYaml) | indent 8 }}
    egress:
      dns:
{{ include "aisolate.peer" .Values.platform.egress.dns | indent 8 }}
      ingressFrom:
{{ include "aisolate.peer" .Values.platform.egress.ingressFrom | indent 8 }}
      {{- /* Bracketed like the peers' label keys: Spring keeps a host's dots only in brackets. */}}
      hosts:
{{- range $host, $peer := .Values.platform.egress.hosts }}
        "[{{ $host }}]":
{{ include "aisolate.peer" $peer | indent 10 }}
{{- else }} {}
{{- end }}
      proxy:
        enabled: {{ gt (len .Values.platform.egress.proxy.domains) 0 }}
        host: egress
        port: 3128
        domains: {{ toJson .Values.platform.egress.proxy.domains }}
    airlockPods:
      replicas: {{ .Values.platform.airlock.replicas }}
      runtimeClassName: {{ .Values.platform.airlock.runtimeClassName | quote }}
    scheduling:
      nodeSelector: {{ toJson .Values.platform.scheduling.nodeSelector }}
      tolerations: {{ toJson .Values.platform.scheduling.tolerations }}
    corsAllowedOrigins: {{ .Values.platform.airlock.corsAllowedOrigins | quote }}
    observability:
      otlpEndpoint: {{ .Values.platform.observability.otlpEndpoint | quote }}
    {{- /* No backend headless: the airlock pods keep their stdout lines alone, no airlock's code can be fetched, and an airlock that keeps conversations keeps them in its pod's memory. */}}
    code:
      url: {{ ternary "" (printf "http://backend.%s.svc:8085/v1/code" .Release.Namespace) .Values.headless | quote }}
    audit:
      url: {{ ternary "" (printf "http://backend.%s.svc:8085/v1/audit/events" .Release.Namespace) .Values.headless | quote }}
      failClosed: {{ .Values.platform.audit.failClosed }}
      stdout: {{ .Values.platform.audit.stdout }}
    conversations:
      url: {{ ternary "" (printf "http://backend.%s.svc:8085/v1/conversations" .Release.Namespace) .Values.headless | quote }}
    llms:
      bedrock:
        crossRegion: {{ .Values.platform.llms.bedrock.crossRegion }}
    gateway:
      maxRequestBytes: {{ include "aisolate.gatewayLimit" (dict "name" "platform.gateway.maxRequestBytes" "value" .Values.platform.gateway.maxRequestBytes "min" 1) }}
      maxAnswerBytes: {{ include "aisolate.gatewayLimit" (dict "name" "platform.gateway.maxAnswerBytes" "value" .Values.platform.gateway.maxAnswerBytes "min" 1) }}
      auditBufferBytes: {{ include "aisolate.gatewayLimit" (dict "name" "platform.gateway.auditBufferBytes" "value" .Values.platform.gateway.auditBufferBytes "min" 1048576) }}
    resources:
      airlock: {{ toJson .Values.platform.airlock.resources }}
      toolServer: {{ toJson .Values.platform.toolServer.resources }}
{{- end -}}
