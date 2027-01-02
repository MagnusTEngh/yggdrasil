{{- /* One app: its access groups, and how Authentik logs people in to it */}}
{{- define "login of an app" }}
{{- $address := printf "https://%s.%s" .name .domain }}
{{- if .app.builtIn }}
- model: authentik_providers_oauth2.oauth2provider
  id: {{ printf "provider %s" .name | quote }}
  identifiers:
    name: {{ printf "%s (built-in)" .name | quote }}
  attrs:
    client_type: confidential
    client_id: {{ .name | quote }}
    client_secret: {{ .secret | quote }}
    grant_types: [authorization_code, refresh_token]
{{- /* Every app has another path for this. It can only lead to the app itself. */}}
    redirect_uris:
      - matching_mode: regex
        url: {{ printf "%s/.*" (regexQuoteMeta $address) | quote }}
    signing_key: !Find [authentik_crypto.certificatekeypair, [name, authentik Self-signed Certificate]]
    property_mappings:
      - !Find [authentik_providers_oauth2.scopemapping, [managed, goauthentik.io/providers/oauth2/scope-openid]]
      - !Find [authentik_providers_oauth2.scopemapping, [managed, goauthentik.io/providers/oauth2/scope-email]]
      - !Find [authentik_providers_oauth2.scopemapping, [managed, goauthentik.io/providers/oauth2/scope-profile]]
{{- else }}
- model: authentik_providers_proxy.proxyprovider
  id: {{ printf "provider %s" .name | quote }}
  identifiers:
    name: {{ printf "%s (in front)" .name | quote }}
  attrs:
    mode: proxy
    external_host: {{ $address | quote }}
    internal_host: {{ if .app.startPage }}http://start-page.game-servers.svc.cluster.local{{ else }}{{ printf "http://app.%s.svc.cluster.local" .name | quote }}{{ end }}
{{- /* An app may have a password of its own, which it asks for in this header */}}
    intercept_header_auth: false
{{- /* When this ends, Authentik checks the access groups again. In the middle of something,
an app can lose what someone just typed, so not every hour as by default. */}}
    access_token_validity: hours=24
{{- end }}
    authorization_flow: !Find [authentik_flows.flow, [slug, default-provider-authorization-implicit-consent]]
    invalidation_flow: !Find [authentik_flows.flow, [slug, default-provider-invalidation-flow]]
- model: authentik_core.application
  id: {{ printf "app %s" .name | quote }}
  identifiers:
    slug: {{ .name | quote }}
  attrs:
    name: {{ .name | quote }}
    provider: !KeyOf {{ printf "provider %s" .name | quote }}
    meta_launch_url: {{ $address | quote }}
{{- /* A rule that someone adds by hand can only close the app further */}}
    policy_engine_mode: all
{{- /* One rule instead of a line for each group, so that a group that is taken out of
the app file loses its access */}}
- model: authentik_policies_expression.expressionpolicy
  id: {{ printf "access %s" .name | quote }}
  identifiers:
    name: {{ printf "Access to %s" .name | quote }}
  attrs:
    expression: {{ printf "return request.user.is_superuser or ak_is_group_member(request.user, name__in=%s)" (toJson .app.access) | quote }}
- model: authentik_policies.policybinding
  identifiers:
    target: !KeyOf {{ printf "app %s" .name | quote }}
    order: 0
  attrs:
    policy: !KeyOf {{ printf "access %s" .name | quote }}
    enabled: true
    negate: false
    failure_result: false
{{- end }}

{{- define "blueprint" }}
version: 1
metadata:
  name: Apps
entries:
{{- /* On a new cluster, Authentik reads its own files at the same time as this one, which
looks things up from these */}}
{{- range list "Default - Provider authorization flow (implicit consent)" "Default - Provider invalidation flow" "System - OAuth2 Provider - Scopes" "System - Proxy Provider - Scopes" }}
- model: authentik_blueprints.metaapplyblueprint
  attrs:
    identifiers:
      name: {{ . }}
    required: true
{{- end }}
{{- range .entries }}
{{ . | trim }}
{{- end }}
{{- /* Serves the pages of the apps that have Authentik in front */}}
- model: authentik_outposts.outpost
  identifiers:
    managed: goauthentik.io/outposts/embedded
  attrs:
    providers: {{ if not .front }}[]{{ end }}
    {{- range .front }}
      - !KeyOf {{ printf "provider %s" . | quote }}
    {{- end }}
{{- /* Authentik keeps what this file no longer names, so name what must go */}}
{{- range $name, $app := .apps }}
{{- if $app.builtIn }}
- model: authentik_providers_proxy.proxyprovider
  state: absent
  identifiers:
    name: {{ printf "%s (in front)" $name | quote }}
{{- else }}
- model: authentik_providers_oauth2.oauth2provider
  state: absent
  identifiers:
    name: {{ printf "%s (built-in)" $name | quote }}
{{- end }}
{{- end }}
{{- /* The space of a removed app stays: infrastructure/apps/find-apps.yaml. So does the one
of a game server. */}}
{{- range (lookup "v1" "Namespace" "" "").items }}
{{- $name := .metadata.name }}
{{- $app := and (eq (dig "labels" "yggdrasil/app-file" "" .metadata) "true") (not ($.root.Files.Get (printf "apps/%s/app.yaml" $name))) }}
{{- $game := eq (dig "labels" "yggdrasil/game-server" "" .metadata) "true" }}
{{- if and (or $app $game) (not (hasKey $.apps $name)) }}
- model: authentik_core.application
  state: absent
  identifiers:
    slug: {{ $name | quote }}
- model: authentik_policies_expression.expressionpolicy
  state: absent
  identifiers:
    name: {{ printf "Access to %s" $name | quote }}
- model: authentik_providers_proxy.proxyprovider
  state: absent
  identifiers:
    name: {{ printf "%s (in front)" $name | quote }}
- model: authentik_providers_oauth2.oauth2provider
  state: absent
  identifiers:
    name: {{ printf "%s (built-in)" $name | quote }}
{{- end }}
{{- end }}
{{- end }}
