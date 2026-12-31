{{- /*
What this chart uses of each app file: the access groups and whether the app has its own
login. An app file with a mistake in one of those is left out, so its app doesn't open.
infrastructure/apps/chart/templates/_problems.tpl tells its writer what is wrong.
*/}}
{{- define "apps" }}
{{- $apps := dict }}
{{- range $path, $_ := .Files.Glob "apps/*/app.yaml" }}
{{- $file := $.Files.Get $path | fromYaml }}
{{- $wrong := or (hasKey $file "Error") (not (kindIs "slice" $file.access)) (not (has $file.login (list nil "built-in"))) }}
{{- range $file.access }}
{{- if not (kindIs "string" .) }}{{ $wrong = true }}{{ end }}
{{- end }}
{{- if not $wrong }}
{{- $_ := set $apps (base (dir $path)) (dict "access" $file.access "builtIn" (eq (toString $file.login) "built-in")) }}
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
