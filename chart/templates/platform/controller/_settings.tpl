{{/* What the chart decided at install time and no document carries: the controller renders with it. The file
     /etc/aisolate/settings.yaml, carried by the controller's pod template (aisolate.dev/settings), never a ConfigMap:
     nobody who may write ConfigMaps rewrites it. */}}
{{- define "aisolate.controllerSettings" -}}
{{- /* Every peer the pods reach names its port; ingressFrom reaches the pods' own. */ -}}
{{- with .Values.platform.identity.egress }}{{ $_ := required "platform.identity.egress.port is required" .port }}{{ end -}}
{{- with .Values.platform.egress.dns }}{{ $_ := required "platform.egress.dns.port is required" .port }}{{ end -}}
{{- range $host, $peer := .Values.platform.egress.hosts }}{{ $_ := required (printf "platform.egress.hosts.%s.port is required" $host) $peer.port }}{{ end -}}
{{- /* Refused here, which renders headless too, where no backend is: the backend refuses it at start, and Recreate stops the running one first. Without the value, as the backend's other settings. */ -}}
{{- if not (has .Values.platform.audit.text (list "sealed" "clear")) }}{{ fail "platform.audit.text must be sealed or clear" }}{{ end -}}
{{- if not (has .Values.platform.llms.bedrock.crossRegion (list "any" "geography" "none")) }}{{ fail "platform.llms.bedrock.crossRegion must be any, geography or none" }}{{ end -}}
{{- /* The controller binds it into an int and does not start above 2147483647, below 1 or below the airlock replicas (each pod holds its share of the limit): refuse here, in its words. A values file gives a float64, so check it whole first. */ -}}
{{- $calls := .Values.platform.tools.callsPerMinute }}
{{- if not (and (has (kindOf $calls) (list "int64" "float64")) (eq (floor (float64 $calls)) (float64 $calls)) (le (float64 $calls) 2147483647.0)) }}{{ fail "platform.tools.callsPerMinute must be a whole number from 1 to 2147483647" }}{{ end -}}
{{- if lt (float64 $calls) 1.0 }}{{ fail (printf "platform.tools.callsPerMinute is at least 1, not %d" ($calls | int64)) }}{{ end -}}
{{- if lt (float64 $calls) (float64 .Values.platform.airlock.replicas) }}{{ fail (printf "platform.tools.callsPerMinute is at least platform.airlock.replicas, %d, not %d" (.Values.platform.airlock.replicas | int64) ($calls | int64)) }}{{ end -}}
{{- /* The controller binds it into an int and does not start above 2147483647 or below 1: refuse here, in its words. A values file gives a float64, so check it whole first. */ -}}
{{- $lent := .Values.platform.lending.maxAirlocks }}
{{- if not (and (has (kindOf $lent) (list "int64" "float64")) (eq (floor (float64 $lent)) (float64 $lent)) (le (float64 $lent) 2147483647.0)) }}{{ fail "platform.lending.maxAirlocks must be a whole number from 1 to 2147483647" }}{{ end -}}
{{- if lt (float64 $lent) 1.0 }}{{ fail (printf "platform.lending.maxAirlocks is at least 1, not %d" ($lent | int64)) }}{{ end -}}
{{- /* The controller binds it into a long and does not start below 1; above 2147483647 the chart refuses it as it does the others. A values file gives a float64, so check it whole first. */ -}}
{{- $ans := .Values.platform.connectors.maxAnswerBytes }}
{{- if not (and (has (kindOf $ans) (list "int64" "float64")) (eq (floor (float64 $ans)) (float64 $ans)) (le (float64 $ans) 2147483647.0)) }}{{ fail "platform.connectors.maxAnswerBytes must be a whole number from 1 to 2147483647" }}{{ end -}}
{{- if lt (float64 $ans) 1.0 }}{{ fail (printf "platform.connectors.maxAnswerBytes is at least 1, not %d" ($ans | int64)) }}{{ end -}}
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
      tokenUri: {{ include "aisolate.identity.tokenUri" . | quote }}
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
    tools:
      callsPerMinute: {{ $calls | int64 }}
    lending:
      maxAirlocks: {{ $lent | int64 }}
    connectors:
      maxAnswerBytes: {{ $ans | int64 }}
    scheduling:
      nodeSelector: {{ toJson .Values.platform.scheduling.nodeSelector }}
      tolerations: {{ toJson .Values.platform.scheduling.tolerations }}
    corsAllowedOrigins: {{ include "aisolate.airlock.corsAllowedOrigins" . | quote }}
    observability:
      otlpEndpoint: {{ .Values.platform.observability.otlpEndpoint | quote }}
    {{- /* No backend headless: the airlock pods keep their stdout lines alone, no airlock's code can be fetched, and an airlock that keeps conversations keeps them in its pod's memory. */}}
    code:
      url: {{ ternary "" (printf "http://backend.%s.svc:8085/v1/code" .Release.Namespace) .Values.headless | quote }}
    audit:
      url: {{ ternary "" (printf "http://backend.%s.svc:8085/v1/audit/events" .Release.Namespace) .Values.headless | quote }}
      failClosed: {{ .Values.platform.audit.failClosed }}
      stdout: {{ .Values.platform.audit.stdout }}
      text: {{ .Values.platform.audit.text }}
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
