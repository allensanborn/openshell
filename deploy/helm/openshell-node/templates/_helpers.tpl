# SPDX-License-Identifier: Apache-2.0

{{- define "openshell-node.name" -}}
openshell-node
{{- end -}}

{{- define "openshell-node.fullname" -}}
{{- if contains "openshell-node" .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-node" .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "openshell-node.labels" -}}
app.kubernetes.io/name: {{ include "openshell-node.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
{{- end -}}

{{- define "openshell-node.nodeImage" -}}
{{- $img := .Values.node.image -}}
{{- $registry := $img.registry | default (((.Values.openshell.global | default dict).image | default dict).registry | default "ghcr.io") -}}
{{- $tag := $img.tag | default .Chart.AppVersion -}}
{{- $base := printf "%s/%s" $registry $img.repository -}}
{{- if $img.digest -}}
{{- printf "%s@%s" $base $img.digest -}}
{{- else -}}
{{- printf "%s:%s" $base $tag -}}
{{- end -}}
{{- end -}}

{{- define "openshell-node.gatewayServiceAccountName" -}}
{{- $sa := ((.Values.openshell.serviceAccount | default dict).name) -}}
{{- if $sa -}}
{{- $sa -}}
{{- else -}}
{{- if contains "openshell" .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-openshell" .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}
