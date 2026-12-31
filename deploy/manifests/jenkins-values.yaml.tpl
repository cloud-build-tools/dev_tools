# Build Tools Jenkins Controller（EKS 内单副本 + EBS PVC + NLB 直通）
# 由 deploy-build-tools-aws.sh 渲染；业务类全局变量放 build-tools-extra-values.yaml 覆盖
controller:
  replicas: 1
  numExecutors: 0
  admin:
    username: "@@ADMIN_USER@@"
    password: "@@ADMIN_PASSWORD@@"
  serviceType: ClusterIP
  agentListenerEnabled: false
  nodeSelector:
    workload.domain: "@@CONTROL_DOMAIN@@"
  storageClass: "@@STORAGE_CLASS@@"
  resources:
    requests:
      cpu: "300m"
      memory: "1Gi"
    limits:
      cpu: "2"
      memory: "3Gi"
  JCasC:
    configScripts:
      build-tools-cloud: |
        credentials:
          system:
            domainCredentials:
              - credentials:
                  - string:
                      scope: GLOBAL
                      id: "build-tools-k8s-token"
                      secret: "@@JENKINS_SA_TOKEN@@"
                      description: "EKS API token for jenkins SA (long-lived, from Secret jenkins-sa-token)"
        jenkins:
          globalNodeProperties:
            - envVars:
                env:
                  - key: BUILD_TOOLS_EKS_CLUSTER_NAME
                    value: "@@CLUSTER_NAME@@"
                  - key: BUILD_TOOLS_EKS_BUILD_NODEGROUP
                    value: "@@BUILD_NG_NAME@@"
                  - key: BUILD_TOOLS_AWS_REGION
                    value: "@@AWS_REGION@@"
                  - key: BUILD_TOOLS_NODE_CONTROL_ROLE_ARN
                    value: "arn:aws:iam::@@AWS_ACCOUNT_ID@@:role/@@NODE_CONTROL_ROLE@@"
                  - key: BUILD_TOOLS_NODE_CONTROL_ENABLED
                    value: "@@NODE_CONTROL_ENABLED@@"
                  - key: BUILD_TOOLS_NODE_CONTROL_DRAIN
                    value: "true"
                  - key: BUILD_TOOLS_NODE_CONTROL_DELETE_TIMEOUT_SECONDS
                    value: "@@NODE_CONTROL_TIMEOUT@@"
                  - key: BUILD_TOOLS_BUILD_NODE_TARGET_TOTAL
                    value: "@@BUILD_TARGET_TOTAL@@"
                  - key: BUILD_TOOLS_STAGING_S3_BUCKET
                    value: "@@STAGING_BUCKET@@"
                  - key: BUILD_TOOLS_STAGING_S3_REGION
                    value: "@@AWS_REGION@@"
                  - key: BUILD_TOOLS_STAGING_S3_PREFIX
                    value: "@@STAGING_PREFIX@@"
          clouds:
            - kubernetes:
                name: "build-tools"
                serverUrl: "https://kubernetes.default.svc.cluster.local"
                skipTlsVerify: true
                namespace: "@@BUILD_NAMESPACE@@"
                credentialsId: "build-tools-k8s-token"
                jenkinsUrl: "http://jenkins.jenkins.svc.cluster.local:8080"
                webSocket: true
                templates:
                  - name: "build-tools-pod"
                    label: "jenkins=build-tools-slave"
                    nodeSelector: "workload.domain=build-tools"
                    serviceAccount: "build-tools"
                    yaml: |
                      spec:
                        tolerations:
                          - key: dedicated
                            operator: Equal
                            value: build-tools
                            effect: NoSchedule
            - kubernetes:
                name: "build-tools-delivery"
                serverUrl: "https://kubernetes.default.svc.cluster.local"
                skipTlsVerify: true
                namespace: "@@DELIVERY_NAMESPACE@@"
                credentialsId: "build-tools-k8s-token"
                jenkinsUrl: "http://jenkins.jenkins.svc.cluster.local:8080"
                webSocket: true
                templates:
                  - name: "build-tools-delivery-pod"
                    label: "jenkins=build-tools-delivery-slave"
                    nodeSelector: "workload.domain=build-tools-delivery"
                    serviceAccount: "build-tools-delivery"
                    yaml: |
                      spec:
                        tolerations:
                          - key: dedicated
                            operator: Equal
                            value: build-tools-delivery
                            effect: NoSchedule

persistence:
  enabled: true
  storageClass: "@@STORAGE_CLASS@@"
  size: "20Gi"
  accessMode: "ReadWriteOnce"
