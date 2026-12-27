# v1 冒烟验收清单（首次部署与每次升级后逐项过）

- [ ] 容器健康：`docker compose ps` 显示 healthy，日志无反复重启
- [ ] 网关可达：浏览器开 http://localhost:18789 能登录
- [ ] 原生完整：容器内 `/app/extensions`、`/app/docs` 存在（没被删）
- [ ] 版本正确：`docker exec jimi-agent-pro openclaw --version` 与 .env IMAGE_TAG 一致
- [ ] 记忆在：问它一件旧事，能答上（workspace/memory 已迁移）
- [ ] 技能在：技能列表能看到原有技能，抽一个跑通
- [ ] 模型通：主模型发一条消息有回复；fallback 模型各试一条
- [ ] 浏览器通：让它打开一个网页并汇报标题
- [ ] 插件能装：运行期装一个原生插件成功（npm 走 npmmirror）
- [ ] 配置不被还原：在 App 里改一个设置，重启容器后还在
- [ ] 审批/登录不丢：重启后已批准的命令、已登录的账号仍在
- [ ] 宿主机穿透：容器内能读 /host 下文件（满血开关开时）
- [ ] 素材目录：容器内 /data 能看到 Materials 内容
