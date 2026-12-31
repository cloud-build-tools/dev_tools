apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: build-tools-node-control
rules:
  - apiGroups: [""]
    resources: ["nodes"]
    verbs: ["get", "list", "watch", "patch", "delete"]
  - apiGroups: [""]
    resources: ["pods"]
    verbs: ["get", "list"]
  - apiGroups: [""]
    resources: ["pods/eviction"]
    verbs: ["create"]
  # drain 需要读这些控制器才能判断哪些 Pod 该跳过
  - apiGroups: ["apps"]
    resources: ["daemonsets", "replicasets", "statefulsets"]
    verbs: ["get", "list"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: build-tools-node-control-delivery
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: build-tools-node-control
subjects:
  - kind: ServiceAccount
    name: build-tools-delivery
    namespace: @@DELIVERY_NAMESPACE@@
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: build-tools-node-control-trusted
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: build-tools-node-control
subjects:
  - kind: ServiceAccount
    name: build-tools-node-control
    namespace: @@CONTROL_NAMESPACE@@
