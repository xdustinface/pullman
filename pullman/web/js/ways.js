// How the sessions on an account are paid for, for the board and the setup page.

/* The two kinds of account a provider has: one on a plan, and one that pays by API usage. `act`
   starts a sign-in and `again` repeats it. A kind with a `key` is signed in to by pasting one. */
const PAY_WAYS = {
  claude: [
    { api: false, how: "With a Claude subscription", act: "Sign in",
      says: "Sessions use what your plan includes. You sign in at claude.ai." },
    { api: true, how: "By API usage", act: "Sign in", again: "Sign in again",
      says: "Anthropic bills what sessions use. You sign in at platform.claude.com, so there is no key to paste.",
      place: "the Claude Console", biller: "Anthropic", usage: "https://platform.claude.com/usage" },
  ],
  codex: [
    { api: false, how: "With a ChatGPT subscription", act: "Sign in",
      says: "Sessions use what your plan includes. You sign in at chatgpt.com." },
    { api: true, how: "By API usage", act: "Paste a key", again: "Replace key",
      says: "OpenAI bills what sessions use. You paste an API key made at platform.openai.com.",
      key: "OpenAI API key", make: "Make a key at platform.openai.com",
      biller: "OpenAI", usage: "https://platform.openai.com/analytics/usage" },
  ],
};

/* The ways to pay for the sessions of the provider `p`, or none when it has only one sign-in. */
const payWays = p => (p.api_plan && PAY_WAYS[p.id]) || [];
const apiWay = id => (PAY_WAYS[id] || []).find(w => w.api) || {};

/* A row for each way, with what `button` draws for it at its end. */
const wayRows = (ways, button) => ways.map(w => `<div class="way"><div class="two"><b>${w.how}</b><small>${w.says}</small></div>${button(w)}</div>`).join("");

/* Where the sign-in `flow` stands with an API key: "paste" while it waits for one, "store" while
   the provider takes it, and "" when it is about no key. */
function keyStep(flow) {
  if (flow.step !== "waiting" || !flow.api || !apiWay(flow.provider).key) return "";
  // Without a page to make a key on yet, it is about to ask for one.
  return flow.takes_key || !flow.url ? "paste" : "store";
}

/* Names the sign-in `flow`, so what is typed for it never moves into another one's field. */
const signInName = flow => `${flow.provider}:${flow.account || ""}:${flow.api ? 1 : ""}`;

const keyNote = label => `${label} keeps the key on this machine. It only finds out whether the key works when a session first uses it.`;

/* `text` with a capital and a full stop, for a reason the server gives in lower case. */
const sentence = text => `${text.charAt(0).toUpperCase()}${text.slice(1)}${/[.!?]$/.test(text) ? "" : "."}`;
