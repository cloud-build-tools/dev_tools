apiVersion: v1
kind: ServiceAccount
metadata:
  name: build-tools
  namespace: @@BUILD_NAMESPACE@@
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: build-tools-delivery
  namespace: @@DELIVERY_NAMESPACE@@
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: build-tools-node-control
  namespace: @@CONTROL_NAMESPACE@@
automountServiceAccountToken: false
