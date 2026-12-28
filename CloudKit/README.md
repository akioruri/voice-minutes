# 语音纪要 · CloudKit

容器 `iCloud.com.akioruri.voiceminutes.library`，团队 `727SCA59NY`，私有数据库。
Development 与 Production 已回读核对，均与 [schema.ckdb](schema.ckdb) 一致，共 8 种业务记录、42 个字段。系统 Users 和系统字段不计入。

[结构总览](Storage.html) · [云端 ER 图](CloudKit-ER.svg) · [SQLite ER 图](SQLite-ER.svg) · [建表 SQL](SQLite-schema.sql) · [同步与验收](../SYNC.md)

| Zone | Record Type |
| --- | --- |
| VoiceMinutesLibrary | Prompt、Folder、Meeting、Speaker、Sentence、Annotation、Minutes |
| VoiceMinutesAudio | Recording |

同区关联使用 REFERENCE，跨区 Recording.meetingID 使用规范 UUID 字符串。用户正文、标题、名称、说话人标签使用 ENCRYPTED STRING。只有 Recording.asset 是 ASSET。节点不另存一份 recordName 字段。

## 只读复核

在仓库根目录执行。需要具有两个环境读取权限的本机 cktool 令牌。

```bash
out=$(mktemp -d)
xcrun cktool export-schema --team-id 727SCA59NY --container-id iCloud.com.akioruri.voiceminutes.library --environment development --output-file "$out/development.ckdb"
xcrun cktool export-schema --team-id 727SCA59NY --container-id iCloud.com.akioruri.voiceminutes.library --environment production --output-file "$out/production.ckdb"
python3 Tests/check_schema.py "$out/development.ckdb" "$out/production.ckdb"
```

旧测试客户端使用不同的云端布局，请勿与此版本混用。新库不导入旧版本的会议、录音、提示词或同步游标。环境由签名授权决定。TestFlight 和 App Store 分发使用 Production，开发签名使用 Development。无签名 Release 构建仅用于编译验证，无法验证生产同步。
