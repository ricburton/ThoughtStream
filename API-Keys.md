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

## Where keys are kept

Each key you connect is saved in your Mac’s Keychain, in its own item that is
not synchronized to iCloud, and restored the next time ThoughtStream opens.
Nothing is copied into preferences or the conversation store. A restored key
is not checked again at launch; the provider reports a revoked or expired key
when you send a message. If the Keychain cannot be read or changed, the
previous connection stays as it was and Settings explains what to do.

**Remove Key** (or **Disconnect** for OpenRouter) deletes the saved key from
this Mac. Revoke the key with its provider to disable it everywhere.

## Amazon Ergo

In **Settings → Accounts → Amazon Ergo**, choose **Get API Key…** to open
Amazon Bedrock in US West (Oregon). Sign in to AWS, open **API keys**, and create
a key with permission to invoke Ergo. Connect that key in ThoughtStream.
The connection check sends a small test prompt and succeeds only after Ergo
returns a completed answer. **Remove Key** disconnects Ergo on this Mac.

Choose **Amazon Ergo** in the provider menu for a new chat. The default is
**Ergo 1.0**, using `global.amazon.ergo-1.0` with **Max** reasoning. The
**Ergo 1.0 · US** profile limits inference to US regions. Ergo accepts text;
image attachments require a different model. It uses the installed Codex
agent engine for local tools, approvals, streaming, and conversation history,
with a separate Bedrock configuration and no change to your OpenAI account.
Bedrock's endpoint does not support built-in server-side web search.

AWS charges for usage; there is no separate Ergo credit bundle to purchase.
The global profile costs $1 per million input tokens and $3 per million output
tokens as of December 1, 2026. New-account credits depend on AWS eligibility.
Check billing and inference quotas in your AWS account before extended use.

Official references: [Ergo model and pricing](https://docs.aws.amazon.com/bedrock/latest/userguide/model-card-amazon-ergo-1-0.html),
[Bedrock API keys](https://docs.aws.amazon.com/bedrock/latest/userguide/getting-started-api-keys.html),
and [Ergo with Codex](https://docs.aws.amazon.com/bedrock/latest/userguide/model-card-amazon-ergo-1-0-coding-tools.html).

## OpenRouter

Open **Settings → Accounts → OpenRouter** and choose **Sign in with OpenRouter…**.
Your default browser opens OpenRouter, where you sign in and authorize the
connection. A temporary localhost callback returns authorization to ThoughtStream;
PKCE and a unique state protect the exchange. You can cancel the sign-in in
Settings or by closing Settings. No CLI is required.

You can also choose **Get API Key…** and enter a key manually. Both methods
verify account metadata without generating a paid response and save the key in
your Mac’s Keychain, so the connection is restored on the next launch. The old
account remains connected if authorization, verification, or Keychain storage
fails. **Disconnect** removes the saved connection from this Mac; revoke the
key in your OpenRouter account if you also want to disable it on the service.

Choose **OpenRouter** in the provider menu, then **Search OpenRouter Models…**
in the model menu. Search by model name or its exact `provider/model` ID. The
catalog comes from OpenRouter's live chat model API; **Refresh Models** fetches
new releases. Existing chats keep their selected model. You can also use
**Add Model…** for a provider-supplied model ID.

Replies stream into the conversation. Models advertising image input accept
attachments; models advertising tools can use the app's local tools and normal
approval controls. OpenRouter bills usage to your account, and a listed model
still depends on your credits and the provider's availability. Models for
embeddings or other non-chat endpoints are not included in the chat picker.

Official references: [OAuth PKCE](https://openrouter.ai/docs/guides/overview/auth/oauth),
[API keys](https://openrouter.ai/settings/keys), [model catalog](https://openrouter.ai/docs/guides/overview/models), and
[authentication](https://openrouter.ai/docs/api_reference/authentication).

## Other provider accounts

Use the provider’s **Sign In** button to return to your CLI account; this also removes the saved key.
Changing accounts waits until that provider's active tasks finish.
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
key. Server keys are saved in the Keychain per server address; removing a
server also removes its saved key.

These servers appear under **Local Model**, including remote servers. Remote
servers receive your messages and do not serve as automatic offline fallback.

Gemini and Grok API-key chats have their own CLI runtime directories.
If managed or project CLI settings could override the API destination or
authentication method, ThoughtStream reports the conflict before starting the
request. Existing CLI settings are preserved.
