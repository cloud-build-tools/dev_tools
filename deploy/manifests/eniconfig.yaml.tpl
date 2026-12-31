# ENIConfig：每个可用区一个，metadata.name 必须等于节点 topology.kubernetes.io/zone 的值
apiVersion: crd.k8s.amazonaws.com/v1alpha1
kind: ENIConfig
metadata:
  name: __AZ__
spec:
  securityGroups:
    - __SG__
  subnet: __POD_SUBNET__
