# 语音纪要存储与同步

## 数据边界

[LibraryStore](VoiceMinutes/Models/LibraryStore.swift) 定义两端的八种实体，以及 fetch、save、delete、fileURL 和 saveRecording。业务实体使用同名字段和 UUID。日期在 Swift 中用 Date、SQLite 中用 Unix 秒，CloudKit 中用 TIMESTAMP。
[SQLite](VoiceMinutes/Stores/SQLiteLibraryStore.swift) 与 [CloudKit](VoiceMinutes/Services/Sync/CloudLibraryStore.swift) 复用 RecordRow 编解码。应用编辑走本地事务，CKSyncEngine 负责批量上传。直接单条远端操作没有本地事务的级联语义，不能替代应用的整场会议删除流程。

每个环境和账号隔离。正式版主库为 `VoiceMinutes/recordings.sqlite`，开发版主库为 `VoiceMinutes/Development/recordings.sqlite`。环境判定为 Local 时使用 `VoiceMinutes/Local/`。其他账号使用各自环境目录下的 `Accounts/<accountHash>/`。本地 user_version 为 3，首次启动自动建库，不迁移旧测试数据。与云端结构并排查看可打开 [Storage.html](CloudKit/Storage.html)。

## 当前内容

- Prompt 使用 SQLite 保存，AppSettings 绑定当前库。KVS 不再镜像整个提示词库。默认提示词选择仍是偏好。移除模板后文件夹引用置空。
- Folder 和 Meeting 使用 deletedAt 软删除。现有文件夹删除操作将会议移到未分类。永久删除会议时，子记录、缓存和全文检索在同一事务中清理，文件可通过删除标记在重启后补清。
- 每个 Sentence 单独保存，Speaker 按会议和 sourceLabel 唯一。复合外键禁止跨会议发言人。删除发言人保留句子。重新转写替换当前句子。分句估算标志及生成模型不属于这版共享字段。
- Annotation.content 为原文，aiContent 只保留最近回复。时间锚点也用于带时间的笔记，因此 position 非负表示笔记，负数表示录音标记（第一个为 -1）。两端均遵循此约定。
- Minutes.meeting 唯一。两端按会议 ID 派生独立且稳定的纪要 UUID，Markdown 直接写字符串。重新生成时覆盖。没有业务历史表。CloudKit 单记录大小限制仍适用，超限的失败项保留在本地。
- Recording.asset 在 SQLite 保存文件键，录音文件独立存放。模型支持每场多条录音，现有录制、导入及播放界面使用主录音，其记录名和会议 UUID 相同但区域不同。本机目录为 Meetings/&lt;meetingID&gt;/audio.m4a。额外录音使用 recordingID.m4a。缓存按录音 ID 管理。

## 同步

1. 账号校验完成后启动引擎。两个自定义区域独立确认。已确认区域丢失时暂停同步，关闭同步后再开启以重建。引擎状态和录音区游标保存在 syncState。
2. 本地更新同时写入 syncOutbox，键为 zoneName/recordType/recordName。revision 只用于匹配回执。旧回执不能清除后续编辑。同步基线只保存最新确认的服务端字段及快照。
3. 元数据由引擎接收，syncInbox 暂存乱序到达的子记录，按依赖关系处理。冲突时与最近基线比较，独立字段可合并。两端同时修改同一字段时，带有 updatedAt 的记录按较新时间选择，其他记录以服务器为准。并发改写整份逐字稿没有跨批次事务保证。
4. 录音区单独读取不含 asset 的增量，下载时验证对应会议、大小和 SHA-256。原件默认不参与自动缓存回收。关闭录音上传不会删除已上传的数据。
5. 状态、搜索、缓存、失败队列、永久删除标记只属于设备本地。元数据区和录音区不能跨区原子提交。首次恢复需要等待两区同步结束。

## 验收

运行 `bash Tests/run.sh`。架构测试比较 SQL 与应用建表代码，检查云端字段及引用。另可按 [CloudKit/README.md](CloudKit/README.md) 比较 Development 和 Production 实际导出。

隔离测试使用临时数据库、合成静音 M4A、内存 CKRecord 与 CKAsset。覆盖乱序恢复、错位回执、编辑合并、软删除、永久删除、缓存、FTS、磁盘写满、账号隔离与区域恢复。真实 iCloud 的后台推送、并发写入、配额耗尽和重装仍需两台设备验证。客户端支持 Production 和 Development，仅在用户开启同步且有对应容器权限时访问私有库。Local 环境仅使用本地存储。
