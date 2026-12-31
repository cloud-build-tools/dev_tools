# 只给一个固定公网 IP 的入口：NLB(TCP:80) -> 任意节点 NodePort 30080 -> jenkins-controller Pod
apiVersion: v1
kind: Service
metadata:
  name: jenkins-np
  namespace: @@JENKINS_NAMESPACE@@
spec:
  type: NodePort
  # jenkins chart 的 Pod 标签是 app.kubernetes.io/component / app.kubernetes.io/instance，
  # 写成裸 component / instance 时 Endpoints 永远为空，NodePort 上有连接但没有后端。
  selector:
    app.kubernetes.io/component: jenkins-controller
    app.kubernetes.io/instance: jenkins
  ports:
    - name: http
      port: 8080
      targetPort: 8080
      nodePort: @@JENKINS_NODEPORT@@
      protocol: TCP
