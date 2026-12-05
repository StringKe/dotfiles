---
name: context7-mcp
description: 用 Context7 MCP 查第三方库、框架、SDK、CLI 与云服务的当前官方文档（写 API、配置、迁移与专有报错时使用）。
---

# Context7 MCP

1. `resolve-library-id`：传库的官方名字（带标点，如 Next.js、Customer.io）与要查的问题。
2. 选匹配项：名字完全一致、描述相关、代码片段多、来源可信度 High / Medium、benchmark 分高的优先。用户提到版本时选版本专用 ID。结果不对就换别名或换问法。
3. `query-docs`：传选中的库 ID 与一个具体问题，不传单个词。问题跨几个概念（路由、鉴权、缓存）时每个概念各查一次，只有问概念之间怎么配合才合在一起查。
4. 按取到的文档作答，结论附来源。
