{{- /*
Every rule for what an app file says, each with the sentence its writer sees. The checks
and the cluster both use this file. Takes what every template gets, and gives one line
per problem, or nothing.
*/}}
{{- define "problems" }}
{{- $file := .Files.Get "app.yaml" | fromYaml }}
{{- if hasKey $file "Error" }}
- It isn't valid YAML: {{ $file.Error }}
{{- else }}

{{- /* Options */}}
{{- $required := dict
  "owner" "the GitHub username of the app owner"
  "image" "the image with its exact version and fingerprint"
  "port" "the port the app listens on"
  "memory" "the most memory the app may use, such as 256Mi"
  "cpu" "the most CPU cores the app may use, such as 0.5"
  "access" "the access groups that may open the app, such as [friends], or [] for only the platform admin"
  "backup" "the backup choice, nightly or none with a reason"
}}
{{- range $option, $meaning := $required }}
{{- if kindIs "invalid" (index $file $option) }}
- {{ $option }} is missing. Add {{ $meaning }}.
{{- end }}
{{- end }}
{{- $optional := list "agentsMayReadLogs" "database" "internet" "login" "outsideSandbox" "secrets" "settings" "sharedMemory" "storage" "user" }}
{{- $notBuilt := list "statistics" }}
{{- range $option, $_ := $file }}
{{- if has $option $notBuilt }}
- {{ $option }} isn't built yet. Leave it out for now.
{{- else if not (or (hasKey $required $option) (has $option $optional)) }}
- {{ $option }} isn't an option. Check the spelling in docs/reference/app-file.md.
{{- end }}
{{- end }}

{{- /* Values */}}
{{- if not (kindIs "invalid" $file.owner) }}
{{- if not (regexMatch "^[A-Za-z0-9][A-Za-z0-9-]*$" (toString $file.owner)) }}
- owner must be one GitHub username, without @.
{{- end }}
{{- end }}
{{- if not (kindIs "invalid" $file.image) }}
{{- $image := toString $file.image }}
{{- if not (regexMatch "^[^@\\s]+:[^@:/\\s]*[0-9][^@:/\\s]*(@.*)?$" $image) }}
- image must name one exact version, such as :1.0.0. A name such as latest can change.
{{- else if not (regexMatch "^[a-z0-9][a-z0-9._/-]*(:[0-9]+/[a-z0-9._/-]+)?:[A-Za-z0-9_.-]+(@.*)?$" $image) }}
- image must have only small letters before the version, and no https://, such as ghcr.io/name/app:1.0.0.
{{- else if not (contains "@" $image) }}
- image has no fingerprint, the part that starts with @sha256.
{{- else if not (regexMatch "^[^@]+@sha256:[0-9a-f]{64}$" $image) }}
- image has a fingerprint that isn't complete. It is @sha256: and 64 letters and numbers.
{{- end }}
{{- end }}
{{- if not (kindIs "invalid" $file.port) }}
{{- if not (include "whole number" (list $file.port 1024 65535)) }}
- port must be a number from 1024 to 65535.
{{- end }}
{{- end }}
{{- if not (kindIs "invalid" $file.memory) }}
{{- if not (regexMatch "^[1-9][0-9]*(Mi|Gi)$" (toString $file.memory)) }}
- memory must be a whole number with Mi or Gi, such as 256Mi or 1Gi.
{{- else if regexMatch "^([0-9]|1[0-5])Mi$" $file.memory }}
- memory must be at least 16Mi.
{{- end }}
{{- end }}
{{- if not (kindIs "invalid" $file.cpu) }}
{{- if not (and (include "number" $file.cpu) (ge (float64 $file.cpu) 0.01)) }}
- cpu must be a number of cores, at least 0.01, such as 0.5.
{{- end }}
{{- end }}
{{- if not (kindIs "invalid" $file.access) }}
{{- $groups := list }}
{{- range (.Files.Get "access-groups.yaml" | fromYaml).entries }}
{{- $groups = append $groups .identifiers.name }}
{{- end }}
{{- if not (kindIs "slice" $file.access) }}
- access must be a list of access groups, such as [friends].
{{- else }}
{{- range $file.access }}
{{- if not (has . $groups) }}
- access has {{ . | toJson }}, which isn't an access group. Choose from {{ join ", " $groups }}.
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- if not (has $file.login (list nil "built-in")) }}
- login can only be built-in, for an app with its own Authentik login. Leave it out to get Authentik's login page in front of the app.
{{- end }}
{{- if not (kindIs "invalid" $file.backup) }}
{{- if not (kindIs "map" $file.backup) }}
- backup must say nightly, or none with a reason, on the line below it.
{{- else if hasKey $file.backup "none" }}
{{- if not (include "reason" $file.backup.none) }}
- backup.none needs a reason of at least 10 characters, such as "It saves nothing".
{{- end }}
{{- range $option, $_ := omit $file.backup "none" }}
- backup.{{ $option }} can't be used together with backup.none.
{{- end }}
{{- else if not (hasKey $file.backup "nightly") }}
- backup must say nightly, or none with a reason.
{{- else }}
{{- include "nightly problems" $file }}
{{- end }}
{{- end }}
{{- if not (or (kindIs "invalid" $file.outsideSandbox) (include "reason" $file.outsideSandbox)) }}
- outsideSandbox needs a reason of at least 10 characters, such as "Well-known image from the makers of Mealie". Leave it out to run the app in the sandbox.
{{- end }}
{{- if not (kindIs "invalid" $file.user) }}
{{- if not (include "whole number" (list $file.user 1 2147483647)) }}
- user must be a number, 1 or higher. An app can't run as root, which is 0.
{{- end }}
{{- end }}
{{- range $option := list "agentsMayReadLogs" "sharedMemory" }}
{{- $value := index $file $option }}
{{- if not (or (kindIs "invalid" $value) (kindIs "bool" $value)) }}
- {{ $option }} must be true or false.
{{- end }}
{{- end }}

{{- /* Storage */}}
{{- if not (kindIs "invalid" $file.storage) }}
{{- if not (and (kindIs "map" $file.storage) $file.storage) }}
- storage must be lines with a folder and its size, such as /app/data: 5Gi.
{{- else }}
{{- $volumes := dict }}
{{- range $folder, $size := $file.storage }}
{{- if not (regexMatch "^(/[._-]*[A-Za-z0-9][A-Za-z0-9._-]*)+$" $folder) }}
- storage.{{ $folder }} must be the full path of a folder, such as /app/data, with only letters, numbers, dots, _ and -.
{{- else if gt (len $folder) 60 }}
- storage.{{ $folder }} must have at most 60 characters.
{{- else }}
{{- $volume := include "volume name" $folder }}
{{- if hasKey $volumes $volume }}
- storage.{{ $folder }} is too much like {{ index $volumes $volume }}. Both would be called {{ $volume }}.
{{- else if regexMatch "^database-[0-9]+$" $volume }}
- storage.{{ $folder }} would use the storage of the app's database. Choose another folder.
{{- end }}
{{- $_ := set $volumes $volume $folder }}
{{- end }}
{{- if not (regexMatch "^[1-9][0-9]*(Mi|Gi)$" (toString $size)) }}
- storage.{{ $folder }} must have a whole number with Mi or Gi as its size, such as 500Mi or 5Gi.
{{- else if regexMatch "^([0-9]{1,2}|[12][0-9]{2})Mi$" $size }}
- storage.{{ $folder }} must be at least 300Mi.
{{- end }}
{{- end }}
{{- end }}
{{- end }}

{{- /* Database */}}
{{- $database := list }}
{{- if not (kindIs "invalid" $file.database) }}
{{- $database = list "DB_HOST" "DB_NAME" "DB_USER" "DB_PASSWORD" }}
{{- if kindIs "map" $file.database }}
{{- $versions := list }}
{{- range (.Files.Get "postgres-versions.yaml" | fromYaml).spec.images }}
{{- $versions = append $versions (toString .major) }}
{{- end }}
{{- if not (has (toString $file.database.postgres) $versions) }}
- database.postgres must be one of {{ join ", " $versions }}.
{{- end }}
{{- if not (regexMatch "^[1-9][0-9]*(Mi|Gi)$" (toString $file.database.memory)) }}
- database.memory must be a whole number with Mi or Gi, such as 256Mi or 1Gi.
{{- else if lt (include "mebibytes" $file.database.memory | int) 256 }}
- database.memory must be at least 256Mi.
{{- end }}
{{- if not (regexMatch "^[1-9][0-9]*(Mi|Gi)$" (toString $file.database.storage)) }}
- database.storage must be a whole number with Mi or Gi, such as 2Gi.
{{- else if lt (include "mebibytes" $file.database.storage | int) 1024 }}
- database.storage must be at least 1Gi.
{{- end }}
{{- range $option, $_ := omit $file.database "postgres" "memory" "storage" }}
- database.{{ $option }} isn't an option. A database has postgres, memory and storage.
{{- end }}
{{- else if ne (toString $file.database) "outside" }}
- database must be lines with postgres, memory and storage, or the word outside for one that runs outside the cluster.
{{- end }}
{{- end }}

{{- /* Internet */}}
{{- if kindIs "map" $file.internet }}
{{- if not (include "reason" $file.internet.all) }}
- internet.all needs a reason of at least 10 characters, such as "People import recipes from any website".
{{- end }}
{{- range $option, $_ := omit $file.internet "all" }}
- internet.{{ $option }} isn't an option. Write a list of names such as [api.example.com], or all with a reason.
{{- end }}
{{- else if not (kindIs "invalid" $file.internet) }}
{{- /* The last part has a letter, or it would be a number address */}}
{{- if not (include "list of names" (list $file.internet "^([a-z0-9]([a-z0-9-]*[a-z0-9])?\\.)+[a-z]([a-z0-9-]*[a-z0-9])?$")) }}
- internet must be a list of names in small letters, such as [api.example.com], without https://, / or *. For the whole internet, write all with a reason.
{{- end }}
{{- end }}

{{- /* Secrets and settings */}}
{{- $filledIn := prepend $database "APP_URL" }}
{{- if eq (toString $file.login) "built-in" }}
{{- $filledIn = concat $filledIn (list "LOGIN_URL" "LOGIN_ID" "LOGIN_SECRET") }}
{{- end }}
{{- $names := $filledIn }}
{{- if not (kindIs "invalid" $file.secrets) }}
{{- if not (include "list of names" (list $file.secrets "^[A-Z][A-Z0-9_]*$")) }}
- secrets must be a list of names in capitals, such as [WEATHER_API_KEY].
{{- else }}
{{- if ne (len $file.secrets) (len (uniq $file.secrets)) }}
- secrets has the same name twice.
{{- end }}
{{- range $filledIn }}
{{- if has . $file.secrets }}
- secrets can't contain {{ . }}, because the platform fills it in.
{{- end }}
{{- end }}
{{- $names = concat $names $file.secrets }}
{{- end }}
{{- end }}
{{- if not (kindIs "invalid" $file.settings) }}
{{- if not (kindIs "map" $file.settings) }}
- settings must be lines such as LANGUAGE: "en".
{{- else }}
{{- range $key, $value := $file.settings }}
{{- if not (regexMatch "^[A-Za-z_][A-Za-z0-9_]*$" $key) }}
- settings.{{ $key }} must have a name of only letters, numbers and _.
{{- else if has $key $names }}
- settings.{{ $key }} has the same name as a secret or a value the platform fills in.
{{- else if not (kindIs "string" $value) }}
- settings.{{ $key }} must be text. Put quotes around the value.
{{- else }}
{{- /* $$(NAME) is how Kubernetes writes a plain $(NAME) */}}
{{- range regexFindAll "\\$\\([^()]+\\)" ($value | replace "$$" "") -1 }}
{{- if not (has (. | trimPrefix "$(" | trimSuffix ")") $names) }}
- settings.{{ $key }} uses {{ . }}, which isn't filled in. For now it can use {{ range $i, $name := $names }}{{ if $i }}, {{ end }}$({{ $name }}){{ end }}.
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}

{{- /* What is wrong with a nightly backup choice and the extras beside it */}}
{{- define "nightly problems" }}
{{- $nightly := .backup.nightly }}
{{- $database := kindIs "map" .database }}
{{- if not (kindIs "map" $nightly) }}
- backup.nightly must name what the weekly restore check looks for, such as file: notes/index.json{{ if $database }} or table: recipes{{ end }}.
{{- else }}
{{- if not $database }}
{{- if hasKey $nightly "table" }}
- backup.nightly.table needs a database in the cluster. Name a file instead.
{{- end }}
{{- else if not (hasKey $nightly "table") }}
- backup.nightly.table is missing. Name a table in the app's database that always has rows, such as recipes.
{{- else if not (regexMatch "^[A-Za-z_][A-Za-z0-9_]*(\\.[A-Za-z_][A-Za-z0-9_]*)?$" (toString $nightly.table)) }}
- backup.nightly.table must be the name of a table, such as recipes, or stats.visits for one in another schema.
{{- end }}
{{- if and $database (not .storage) }}
{{- if hasKey $nightly "file" }}
- backup.nightly.file needs storage. Leave it out for an app that saves everything in its database.
{{- end }}
{{- else if and (or (hasKey $nightly "file") (not (or $database (hasKey $nightly "table")))) (not (and (kindIs "string" $nightly.file) (regexMatch "^[^/\\s][^/]*(/[^/]+)*$" (toString $nightly.file)) (not (regexMatch "(^|/)\\.\\.?(/|$)" (toString $nightly.file))))) }}
- backup.nightly.file must be the path of a file inside the app's storage folder, without / at the start, such as notes/index.json.
{{- end }}
{{- range $option, $_ := omit $nightly "file" "table" }}
- backup.nightly.{{ $option }} isn't an option. Check the spelling in docs/reference/app-file.md.
{{- end }}
{{- end }}
{{- if not (or .storage $database) }}
- backup.nightly needs storage or a database, because an app without them saves nothing here. Add one, or choose backup.none.
{{- end }}
{{- if and (hasKey .backup "staysUp") (not (include "reason" .backup.staysUp)) }}
- backup.staysUp must say how the app's files are copied safely while it runs, in at least 10 characters.
{{- end }}
{{- if and (hasKey .backup "secondCopy") (not (kindIs "bool" .backup.secondCopy)) }}
- backup.secondCopy must be true or false.
{{- end }}
{{- range $option, $_ := omit .backup "nightly" "staysUp" "secondCopy" }}
- backup.{{ $option }} isn't an option. Check the spelling in docs/reference/app-file.md.
{{- end }}
{{- end }}

{{- /* Each of these gives some text for yes and nothing for no */}}

{{- define "number" }}
{{- if or (kindIs "float64" .) (kindIs "int64" .) (kindIs "int" .) }}yes{{ end }}
{{- end }}

{{- /* Takes a value, the lowest and the highest number */}}
{{- define "whole number" }}
{{- $value := index . 0 }}
{{- if include "number" $value }}
{{- if and (eq (float64 $value) (float64 (int64 $value))) (ge (int64 $value) (int64 (index . 1))) (le (int64 $value) (int64 (index . 2))) }}yes{{ end }}
{{- end }}
{{- end }}

{{- /* Takes a value and the pattern that every name must match */}}
{{- define "list of names" }}
{{- $pattern := index . 1 }}
{{- if kindIs "slice" (index . 0) }}
{{- $wrong := false }}
{{- range index . 0 }}
{{- if not (and (kindIs "string" .) (regexMatch $pattern (toString .))) }}{{ $wrong = true }}{{ end }}
{{- end }}
{{- if and (index . 0) (not $wrong) }}yes{{ end }}
{{- end }}
{{- end }}

{{- /* Turns /app/data into app-data */}}
{{- define "volume name" }}
{{- regexReplaceAll "[^a-z0-9]+" (lower .) "-" | trimAll "-" }}
{{- end }}

{{- /* Turns 1Gi into 1024 */}}
{{- define "mebibytes" }}
{{- if hasSuffix "Gi" . }}{{ mul (trimSuffix "Gi" .) 1024 }}{{ else }}{{ trimSuffix "Mi" . }}{{ end }}
{{- end }}

{{- define "reason" }}
{{- if and (kindIs "string" .) (ge (len (trim (toString .))) 10) }}yes{{ end }}
{{- end }}
