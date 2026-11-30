# Connect with an API key

Open **Settings → Accounts** to connect an OpenAI, Anthropic, Gemini, or xAI
API key. ThoughtStream uses each provider's CLI, so the matching Codex,
Claude Code, Gemini, or Grok CLI must be installed. Gemini API keys use Gemini
CLI; existing Google sign-in can use Antigravity.

Keys are kept in memory until ThoughtStream quits. Use **Connect Local Codex**,
**Connect Local Claude**, or **Use Existing Sign-in** to return to your CLI
account. Changing accounts waits until that provider's active tasks finish.
Gemini and Grok keep API-key chats separate from their sign-in chats; switching
between these starts a new chat and preserves the original conversation.

Gemini, Anthropic, and xAI keys are checked through metadata endpoints. OpenAI
keys are configured in Codex, with access checked when a message is sent.
An accepted key does not guarantee access to every model or sufficient quota.
Model availability refreshes after an account change, while saved conversation
choices remain intact.

For an OpenAI-compatible server, open **Settings → Local Models → Add Server**.
Enter its base URL (an optional `/v1` suffix is accepted) and API key. Use HTTPS
for remote authenticated servers; HTTP with a key is allowed only on loopback.
Choose **API Key…** or **Update Key…** on its row to change or remove the key.
Key changes apply to the next message; a response in progress keeps its current
key. Removing a server also removes its in-memory key.

These servers appear under **Local Model**, including remote servers. Remote
servers receive your messages and do not serve as automatic offline fallback.

Gemini and Grok API mode uses separate CLI settings and history directories.
If managed or project CLI settings could override the API destination or
authentication method, ThoughtStream reports the conflict before starting the
request. Existing CLI settings are preserved.
