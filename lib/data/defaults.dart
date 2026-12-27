import '../ai/message.dart';
import '../ai/provider_config.dart';
import 'assistant.dart';
import 'personas.dart';
import '../core/mew_icons.dart';

const defaultAssistantId = '00000000-0000-4000-8000-00000000c47a';
const defaultAssistantAvatar = 'assets/icons/cat.svg';

const defaultTitlePrompt = '''I will give you some dialogue content in the `<content>` block.
Summarize the conversation between user and assistant into a short title.
1. The title language should match the user's primary language ({locale} if unclear)
2. Do not use punctuation or other special symbols
3. Reply with the title only
4. No more than 12 characters for CJK, 6 words otherwise

<content>
{content}
</content>''';

const defaultSuggestionPrompt =
    '''I will provide chat content in the `<content>` block, between the User and the AI assistant.
Act as the **User** and write 3 short follow-up messages the user is likely to send next.

Rules:
1. One suggestion per line, no numbering, bullets or quotes
2. Use the conversation's language ({locale} if unclear)
3. Each suggestion under 20 characters for CJK, 10 words otherwise
4. Imitate the user's previous style
5. You are the User, not the Assistant

<content>
{content}
</content>''';

const defaultTranslatePrompt = '''You are a translation expert. Translate the text in <source_text> into {target_lang}.
Keep the meaning, tone and formatting (including Markdown). Reply with the translation only.

<source_text>
{source_text}
</source_text>''';

const defaultOcrPrompt = '''Transcribe all text in the image accurately, preserving structure with Markdown.
If the image contains no text, describe it in detail instead. Reply with the result only.''';

const defaultCompressPrompt = '''Stop and write a structured summary of the conversation so far. The summary replaces the history as context, so anything left out is lost.
Do not call tools. Use this Markdown structure and omit empty sections:

[Summary of previous conversation]

## User Goals
## Key Context
## Decisions and Conclusions
## Tool Results and Artifacts
## Open Items
## Current State

Write in the conversation's language ({locale} if unclear). Be specific; quote exact names, values and code.''';

const learningModePrompt = '''The user is STUDYING and asked you to follow these strict rules for this chat:
1. Get to know the user's goals and level first (keep it light).
2. Build on what they already know.
3. Guide, don't hand over answers: use questions, hints and small steps.
4. Check understanding; offer short recaps.
5. Vary the rhythm: explanations, questions, practice.
Never solve homework outright. Work through problems one step at a time, asking one question per step.''';

List<Assistant> defaultAssistants() => [
  Assistant(
    id: defaultAssistantId,
    name: '猫娘',
    avatar: MewIcons.cat,
    systemPrompt: catgirlPersona,
    tags: const ['猫娘', '陪伴'],
    greeting: '主人回来啦？本猫娘已经在这里等了一会儿了，尾巴都摇累了。今天想聊些什么，或者要我帮你整理点什么？',
  ),
  Assistant(
    name: '女仆',
    avatar: MewIcons.chefHat,
    systemPrompt: maidPersona,
    temperature: 0.4,
    localTools: const {LocalTool.timeInfo},
    tags: const ['女仆', '管家'],
    greeting: '欢迎回来，主人。今日的日程与事务已备妥，请问先从哪一件开始安排？',
  ),
  Assistant(
    name: '三月七',
    avatar: MewIcons.snowflake,
    systemPrompt: march7thPersona,
    tags: const ['星穹列车', '存护'],
    greeting: '嘿，开拓者！这回我可没惹麻烦，还随时准备帮上忙。先拍张照留个纪念，然后我们开始吧。',
  ),
];

List<ModeInjection> defaultModes() => [
  ModeInjection(id: '00000000-0000-4000-8000-0000000000a1', name: '学习模式 Learning', content: learningModePrompt),
];

const miaowuProviderId = 'p-miaowu';
const miaowuBaseUrl = 'https://miaoapi.ciyo.kdns.fr/v1';

/// 官方内置供应商 Miaowu（原版二改）。地址不带 /v1 时自动补齐。
ProviderConfig miaowuProvider() => ProviderConfig(
  id: miaowuProviderId,
  kind: ProviderKind.openai,
  name: 'Miaowu',
  baseUrl: miaowuBaseUrl,
  builtIn: true,
  enabled: true,
  official: true,
);

/// 只有一个内置官方供应商，用户可自行增删。
List<ProviderConfig> defaultProviders() => [miaowuProvider()];

/// Normalization never injects providers; user order and enabled state are preserved.
List<ProviderConfig> normalizeProviders(List<ProviderConfig> providers) => providers;

/// Seed used for preset messages of new assistants.
ChatMessage greetingMessage(String text) => ChatMessage.text(Role.assistant, text);
