<?xml version="1.1" encoding="UTF-8"?>
<!--
  最小可用的 Pipeline Job 定义。
  仓库公开版本不附带完整业务流水线脚本（内部有回调地址与业务字段），
  这里只定义 7 个业务参数和一个占位脚本；job-script 阶段会把真正的
  Jenkinsfile 推成 CpsFlowDefinition 覆盖下面的 stub。
-->
<flow-definition plugin="workflow-job">
  <description>Build Tools Android 构建与交付流水线（占位定义，脚本由 job-script 阶段注入）</description>
  <keepDependencies>false</keepDependencies>
  <properties>
    <hudson.model.ParametersDefinitionProperty>
      <parameterDefinitions>
        <hudson.model.StringParameterDefinition>
          <name>task_id</name>
          <description>打包任务唯一标识（必填，整数）</description>
          <trim>true</trim>
        </hudson.model.StringParameterDefinition>
        <hudson.model.StringParameterDefinition>
          <name>github_url</name>
          <description>仓库克隆地址（HTTPS）</description>
          <trim>true</trim>
        </hudson.model.StringParameterDefinition>
        <hudson.model.StringParameterDefinition>
          <name>commit_id</name>
          <description>目标 Commit Hash（必填）</description>
          <trim>true</trim>
        </hudson.model.StringParameterDefinition>
        <hudson.model.StringParameterDefinition>
          <name>version_code</name>
          <description>业务版本号（必填，整数）</description>
          <trim>true</trim>
        </hudson.model.StringParameterDefinition>
        <hudson.model.PasswordParameterDefinition>
          <name>password</name>
          <description>外部签名密钥库密码（与 keystore 成对）</description>
        </hudson.model.PasswordParameterDefinition>
        <hudson.model.TextParameterDefinition>
          <name>keystore</name>
          <description>Base64 PKCS12 密钥库（可选）</description>
          <trim>false</trim>
        </hudson.model.TextParameterDefinition>
        <hudson.model.PasswordParameterDefinition>
          <name>deploy_key</name>
          <description>私仓 SSH Deploy Key（可选）</description>
        </hudson.model.PasswordParameterDefinition>
      </parameterDefinitions>
    </hudson.model.ParametersDefinitionProperty>
  </properties>
  <definition class="org.jenkinsci.plugins.workflow.cps.CpsFlowDefinition" plugin="workflow-cps">
    <script>error('该 Job 尚未注入流水线脚本，请先执行 deploy-build-tools-aws.sh job-script 阶段')</script>
    <sandbox>true</sandbox>
  </definition>
  <triggers/>
  <disabled>false</disabled>
</flow-definition>
