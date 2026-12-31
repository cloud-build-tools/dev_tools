apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: build-tools-cordon
rules:
  - apiGroups: [""]
    resources: ["nodes"]
    verbs: ["get", "patch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: build-tools-cordon
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: build-tools-cordon
subjects:
  - kind: ServiceAccount
    name: build-tools
    namespace: @@BUILD_NAMESPACE@@
---
# 池变更互斥锁（Lease）：构建与交付都会抢同一把锁，避免并发扩缩容互相打架
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: build-tools-eks-nodegroup-lease
  namespace: @@BUILD_NAMESPACE@@
rules:
  - apiGroups: ["coordination.k8s.io"]
    resources: ["leases"]
    verbs: ["get", "list", "watch", "create", "update", "patch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: build-tools-eks-nodegroup-lease-delivery
  namespace: @@BUILD_NAMESPACE@@
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: build-tools-eks-nodegroup-lease
subjects:
  - kind: ServiceAccount
    name: build-tools-delivery
    namespace: @@DELIVERY_NAMESPACE@@
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: build-tools-eks-nodegroup-lease-build
  namespace: @@BUILD_NAMESPACE@@
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: build-tools-eks-nodegroup-lease
subjects:
  - kind: ServiceAccount
    name: build-tools
    namespace: @@BUILD_NAMESPACE@@
