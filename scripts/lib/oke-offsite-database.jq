# Conditions pour qu'une base d'application vive sur OKE (PRD-231). Entree : tableau des objets rendus.
# Arguments : $allowed (["namespace/cluster"]), $trial (bool : essai de restauration, avant la preuve).
# Sortie : la liste des refus, vide si le rendu est admis. Tout ce qui n'est pas reconnu est refuse.
def ref: "\(.metadata.namespace)/\(.metadata.name)";
def plugin: "barman-cloud.cloudnative-pg.io";
map(select(type == "object" and .kind != null)) as $all
| [$all[] | select(.kind == "Cluster" and (.apiVersion | startswith("postgresql.cnpg.io/")))] as $dbs
| [$all[] | select(.kind == "PersistentVolumeClaim" or (.kind == "StatefulSet" and ((.spec.volumeClaimTemplates // []) | length) > 0))
    | "\(.kind)/\(.metadata.name) is not a listed CNPG database"]
+ [if ($dbs | length) == 0 then "no CNPG Cluster is rendered" else empty end]
+ [$dbs[] | . as $db | ref as $ref
    | (if ($allowed | index([$ref])) == null then "Cluster \($ref) is not in the reviewed list of OKE databases" else empty end),
      (if .metadata.annotations["cnpg.io/skipEmptyWalArchiveCheck"] != null then "Cluster \($ref) skips the empty archive check" else empty end),
      ([.spec.plugins[]? | select(.name == plugin and .isWALArchiver == true and .enabled != false) | .parameters.barmanObjectName] as $stores
       | if ($stores | length) != 1 then "Cluster \($ref) has no active WAL archiver"
         elif any($all[]; .kind == "ObjectStore" and .metadata.namespace == $db.metadata.namespace and .metadata.name == $stores[0]
                  and ((.spec.configuration.destinationPath // "") | test("^s3://[a-z0-9-]+/."))
                  and ((.spec.retentionPolicy // "") | test("^[1-9][0-9]*[dwm]$"))
                  and any(.spec.instanceSidecarConfiguration.env[]?; .name == "AWS_ENDPOINT_URL_S3")) | not
         then "Cluster \($ref) archives to no rendered ObjectStore with an S3 destination, an endpoint and a retention" else empty end),
      (if any($all[]; .kind == "ScheduledBackup" and .metadata.namespace == $db.metadata.namespace and .spec.cluster.name == $db.metadata.name
              and .spec.method == "plugin" and .spec.pluginConfiguration.name == plugin and .spec.suspend != true) | not
       then "Cluster \($ref) has no active ScheduledBackup" else empty end)]
# Essai : personne ne peut atteindre l'application. Sources admises : son namespace, l'operateur, les metriques.
+ (if $trial | not then [] else
    [$all[] | select(.kind | IN("Ingress", "Gateway", "HTTPRoute", "GRPCRoute", "TLSRoute", "TCPRoute", "UDPRoute", "IngressRoute", "CiliumEnvoyConfig", "NetworkPolicy"))
      | "\(.kind)/\(.metadata.name) is refused during a restore trial"]
    + [$all[] | select(.kind == "Service" and ((.spec.type // "ClusterIP") != "ClusterIP" or .spec.externalIPs != null))
      | "Service/\(.metadata.name) must be ClusterIP during a restore trial"]
    + [$dbs[].metadata.namespace as $ns
      | [$all[] | select(.kind == "CiliumNetworkPolicy" and .metadata.namespace == $ns)] as $cnps
      | (if any($cnps[]; .spec.endpointSelector == {} and ((.spec.ingress // []) | length) > 0 and .spec.enableDefaultDeny.ingress != false) | not
         then "namespace \($ns) has no default-deny ingress CiliumNetworkPolicy" else empty end),
        ($cnps[] | .metadata.name as $n
         | (if .specs != null then "CiliumNetworkPolicy/\($n) uses specs" else empty end),
           # `{}` : regle sans source, n'admet personne ; une liste vide ne ferme rien (Cilium), donc refusee plus haut.
           (.spec.ingress[]? | select(. != {})
            | if (keys - ["fromEndpoints", "toPorts"]) != [] or ((.fromEndpoints // []) | length) == 0
                 or any(.fromEndpoints[]; (keys - ["matchLabels"]) != []
                        or any((.matchLabels // {}) | to_entries[];
                               (.key | test("namespace")) and ((.key == "k8s:io.kubernetes.pod.namespace" and (.value | IN($ns, "cnpg-system", "monitoring"))) | not)))
              then "CiliumNetworkPolicy/\($n) admits a source outside \($ns), cnpg-system and monitoring" else empty end))]
   end)
