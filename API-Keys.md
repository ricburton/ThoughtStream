# Connect a provider account or API key

Open **Settings → Accounts** and choose a provider. Click its sign-in button to
use your account, or paste an API key and click **Connect with API Key**.
ThoughtStream includes Codex. Claude Code and Grok use their installed CLIs.
For Gemini, install Google's Antigravity CLI (`agy`) or the legacy Gemini CLI
(`gemini`). Both support Google browser sign-in and Google AI Studio keys.

Select **Gemini** above the conversation and open the model menu. With
Antigravity, the menu uses the model names and reasoning levels reported by
`agy models`, including Gemini 4 Neon on accounts that offer it. With an
API key, the menu lists models from Google’s API that can answer a chat.
Use **Refresh Models** to check again or **Add Model…** for a custom ID.

Keys are kept in memory until ThoughtStream quits. Use the provider’s sign-in
button to return to your CLI account. Finish the provider’s active tasks before
switching accounts. Switching between a Gemini or Grok sign-in and an API key
opens a new chat. You can resume the original conversation with its previous
connection method.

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

Gemini and Grok API-key chats have their own CLI runtime directories.
If managed or project CLI settings could override the API destination or
authentication method, ThoughtStream reports the conflict before starting the
request. Existing CLI settings are preserved.
