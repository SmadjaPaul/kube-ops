# Requests d'un rendu Kubernetes (entree : tableau des objets). PLT-760.
# Pod : somme des conteneurs et sidecars (initContainers restartPolicy Always), ou le plus gros initContainer.
# Requests absentes : la limite vaut request (regle Kubernetes) ; ni l'une ni l'autre => listee dans `missing`.
def cpu: if . == null then 0 else tostring | if endswith("m") then rtrimstr("m") | tonumber else tonumber * 1000 end end;
def mem: if . == null then 0 else tostring | capture("^(?<n>[0-9.]+)(?<u>[A-Za-z]*)$")
  | (.n | tonumber) * {"": (1/1048576), k: (1000/1048576), M: (1000000/1048576), G: (1000000000/1048576), Ki: (1/1024), Mi: 1, Gi: 1024}[.u] end;
def req($r): .resources.requests[$r] // .resources.limits[$r];
def total($c): {cpu: (($c | map(req("cpu") | cpu) | add) // 0), mem: (($c | map(req("memory") | mem) | add) // 0)};
def pod: (.containers + [.initContainers[]? | select(.restartPolicy == "Always")]) as $run
  | total($run) as $s | [.initContainers[]? | select(.restartPolicy != "Always") | total([.])] as $i
  | {cpu: ([$s.cpu, $i[].cpu] | max), mem: ([$s.mem, $i[].mem] | max),
     missing: any(.containers[], .initContainers[]?; req("cpu") == null or req("memory") == null)};

map(select(type == "object" and .kind != null)) as $all
| def scaled($o): [$all[] | select((.kind == "ScaledObject" or .kind == "HorizontalPodAutoscaler")
      and .metadata.namespace == $o.metadata.namespace and .spec.scaleTargetRef.name == $o.metadata.name)
    | .spec.maxReplicaCount // .spec.maxReplicas // 1];
# sidecar injecte par le plugin barman-cloud : requests portees par l'ObjectStore, absentes du Cluster
def sidecars($o): [$o.spec.plugins[]? | select(.name == "barman-cloud.cloudnative-pg.io" and .enabled != false)
    | .parameters.barmanObjectName as $n
    | {resources: ([$all[] | select(.kind == "ObjectStore" and .metadata.name == $n and .metadata.namespace == $o.metadata.namespace)
        | .spec.instanceSidecarConfiguration.resources][0])}];
def hook: (.metadata.annotations["helm.sh/hook"] // .metadata.annotations["argocd.argoproj.io/hook"]) != null;
[ $all[]
  | . as $o
  | if .kind == "Deployment" or .kind == "StatefulSet" then
      {type: "run", n: ([(.spec.replicas // 1), scaled($o)[]] | max), p: (.spec.template.spec | pod), surge: (.kind == "Deployment")}
    elif .kind == "DaemonSet" then {type: "run", n: 1, p: (.spec.template.spec | pod)}
    elif .kind == "Cluster" and (.apiVersion | startswith("postgresql.cnpg.io/")) then
      {type: "run", n: (.spec.instances // 1), p: ({containers: ([{resources: .spec.resources}] + sidecars($o))} | pod)}
    elif .kind == "AutoscalingRunnerSet" then {type: "runner", n: (.spec.maxRunners // 1), p: (.spec.template.spec | pod)}
    elif .kind == "CronJob" then {type: "cron", n: 1, p: (.spec.jobTemplate.spec.template.spec | pod)}
    elif .kind == "Job" and (hook | not) then
      {type: "cron", n: (.spec.parallelism // 1), p: (.spec.template.spec | pod)}
    else empty end
  | . + {name: ($o.kind + "/" + $o.metadata.name)} ]
| {cpu: ((map(.p.cpu * .n) | add) // 0 | ceil), mem: ((map(.p.mem * .n) | add) // 0 | ceil),
   run: ((map(select(.type == "run") | .n) | add) // 0),
   runner: ((map(select(.type == "runner") | .n) | add) // 0),
   listeners: (map(select(.type == "runner")) | length),
   cron: ((map(select(.type == "cron") | .n) | add) // 0),
   surgeCpu: ((map(select(.surge) | .p.cpu) | max) // 0 | ceil),
   surgeMem: ((map(select(.surge) | .p.mem) | max) // 0 | ceil),
   missing: [.[] | select(.p.missing) | .name],
   # non comptes : refuses plutot qu'ignores
   unsupported: [$all[] | select(.kind == "ScaledJob" or (.kind == "Pod" and (hook | not))) | .kind + "/" + .metadata.name]}
