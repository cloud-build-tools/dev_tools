# monitor —— Jenkins 失败构建告警

`monitor_aws.sh` 定时扫描 AWS 侧 Jenkins 最近 N 分钟内失败的构建，推送飞书告警卡片，
并用 state 文件按 `job + build` 去重。

## 环境变量

| 变量 | 必填 | 说明 |
| --- | --- | --- |
| `JENKINS_URL` | 是 | Jenkins 地址，`https://` 开头，不要带结尾斜杠 |
| `JENKINS_USER` | 是 | Jenkins 用户名，建议只读专用账号，不要用 admin |
| `JENKINS_TOKEN` | 是 | 该账号的 API Token |
| `FEISHU_WEBHOOK` | 是 | 飞书机器人 webhook 完整地址（含 hook token） |
| `FEISHU_SECRET` | 否 | 机器人签名校验 secret，未开启签名时不设 |
| `JOB_FILTER` | 否 | 逗号分隔的 job 列表，留空扫描全部 job |
| `LOOKBACK_MINUTES` | 否 | 扫描窗口，默认 6 分钟 |
| `STATE_FILE` | 否 | 去重记录文件，默认 `/tmp/jenkins_fail_alerts.state` |

缺任一必填变量时脚本以退出码 2 结束，并在 stderr 指明缺哪个，不会带着空凭据继续跑。

## 注入方式

生产环境用 K8s Secret 注入，不要把值写进 Deployment YAML 或镜像：

```bash
kubectl -n build-tools-jenkins create secret generic build-tools-monitor \
  --from-literal=JENKINS_URL='https://<jenkins-domain>' \
  --from-literal=JENKINS_USER='build-tools-monitor' \
  --from-literal=JENKINS_TOKEN='<api-token>' \
  --from-literal=FEISHU_WEBHOOK='<webhook-url>' \
  --from-literal=FEISHU_SECRET='<sign-secret>'
```

```yaml
envFrom:
  - secretRef:
      name: build-tools-monitor
```

本地调试直接 `export` 后运行，shell history 里不要留明文。

## 凭据轮换

上一版把 Jenkins Token、飞书 webhook 与签名 secret 硬编码在脚本里并提交进了 Git，
这些值必须视为已泄露：

1. Jenkins：在「用户 → 设置 → API Token」撤销旧 Token，重建一个只读账号的 Token；
2. 飞书：机器人设置里重置 webhook 与签名校验 secret，旧 webhook 地址作废；
3. 更新 K8s Secret 后重启 CronJob / 定时任务；
4. 确认 Git 历史里没有其他残留副本（`git log -S` 可查），需要时联系仓库管理员做历史清理。
