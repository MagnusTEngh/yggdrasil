{{- /*
What this chart uses of each app file: the access groups and whether the app has its own
login. If one of those has the wrong form, that app is left out, so it doesn't open and the
others still do. infrastructure/apps/chart/templates/_problems.tpl tells its writer what is wrong.

The start page of a game server is opened like an app, but all of them lead to the same place.
*/}}
{{- define "apps" }}
{{- $apps := dict }}
{{- range $path, $_ := .Files.Glob "apps/*/app.yaml" }}
{{- $file := $.Files.Get $path | fromYaml }}
{{- $wrong := or (hasKey $file "Error") (not (kindIs "slice" $file.access)) (not (has $file.login (list nil "built-in"))) }}
{{- if not $wrong }}
{{- range $file.access }}
{{- if not (kindIs "string" .) }}{{ $wrong = true }}{{ end }}
{{- end }}
{{- end }}
{{- if not $wrong }}
{{- $_ := set $apps (base (dir $path)) (dict "access" $file.access "builtIn" (eq (toString $file.login) "built-in")) }}
{{- end }}
{{- end }}
{{- range $name, $access := .Files.Get "start-pages.yaml" | fromYaml }}
{{- if and (kindIs "slice" $access) (not (hasKey $apps $name)) }}
{{- $_ := set $apps $name (dict "access" $access "builtIn" false "startPage" true) }}
{{- end }}
{{- end }}
{{- toYaml $apps }}
{{- end }}

{{- /*
The password between Authentik and an app with its own login. It is made once and then
read back from the app's space.
*/}}
{{- define "login secret" }}
{{- $existing := lookup "v1" "Secret" . "login" }}
{{- if $existing }}{{ $existing.data.LOGIN_SECRET | b64dec }}{{ else }}{{ randAlphaNum 64 }}{{ end }}
{{- end }}
