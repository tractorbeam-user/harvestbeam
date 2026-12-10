// Saves a note from the feedback form as a new row in the
// "Harvestbeam Support & Bugs" database in Notion.
//
// Needs NOTION_TOKEN (an internal integration's secret, with the database
// added to its connections). NOTION_DATA_SOURCE_ID overrides the database.
// If anything fails the form falls back to email, so no note is lost.

const DATA_SOURCE = process.env.NOTION_DATA_SOURCE_ID || "4329d111-4592-8161-8149-000b43764c52";
const KINDS = { "Bug report": "Bug", "Question": "Question", "Idea": "Feature request", "Feedback": "Feedback" };
const text = (s) => ({ rich_text: chunks(s).map((c) => ({ text: { content: c } })) });
// Notion caps each piece of text at 2,000 characters.
const chunks = (s) => (s ? s.match(/[\s\S]{1,2000}/g).slice(0, 50) : []);

export default async function handler(req, res) {
  if (req.method !== "POST") return res.status(405).json({ error: "POST only" });
  if (!process.env.NOTION_TOKEN) return res.status(503).json({ error: "Not set up" });

  let body = req.body;
  if (typeof body === "string") { try { body = JSON.parse(body); } catch { body = {}; } }
  const { kind = "Feedback", note = "", email = "", version = "", agent = "", website = "" } = body || {};
  // Bots fill the hidden "website" field; people never see it.
  if (website) return res.status(200).json({ ok: true });
  const message = String(note).trim().slice(0, 20000);
  if (!message) return res.status(400).json({ error: "Empty note" });

  const first = message.split("\n")[0].slice(0, 90);
  const title = first + (message.length > first.length ? "…" : "");
  const fromApp = Boolean(version);
  const today = new Date().toLocaleDateString("en-CA", { timeZone: "America/Chicago" });

  const properties = {
    Request: { title: [{ text: { content: title } }] },
    Status: { status: { name: "New" } },
    Type: { select: { name: KINDS[kind] || "Feedback" } },
    Reported: { date: { start: today } },
    Source: { select: { name: fromApp ? "In-app feedback" : "Site form" } },
    Reporter: text(String(email).slice(0, 200)),
    Version: text(String(version).slice(0, 60)),
    Notes: text(message),
  };
  if (fromApp || /Macintosh/.test(agent)) properties.Platform = { multi_select: [{ name: "Mac" }] };
  if (/iPhone/.test(agent)) properties.Platform = { multi_select: [{ name: "iPhone" }] };
  if (/iPad/.test(agent)) properties.Platform = { multi_select: [{ name: "iPad" }] };

  const children = [
    ...chunks(message).map((c) => ({ paragraph: { rich_text: [{ text: { content: c } }] } })),
    { divider: {} },
    { paragraph: { rich_text: [{ text: { content: `${kind} from ${fromApp ? `Harvestbeam ${version}` : "the Harvestbeam site"}${email ? ` · reply to ${email}` : ""}\n${String(agent).slice(0, 400)}` }, annotations: { color: "gray" } }] } },
  ];

  try {
    const r = await fetch("https://api.notion.com/v1/pages", {
      method: "POST",
      headers: {
        Authorization: `Bearer ${process.env.NOTION_TOKEN}`,
        "Notion-Version": "2025-09-03",
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ parent: { type: "data_source_id", data_source_id: DATA_SOURCE }, properties, children }),
    });
    if (!r.ok) {
      console.error("Notion said", r.status, await r.text());
      return res.status(502).json({ error: "Could not save" });
    }
    const page = await r.json();
    return res.status(200).json({ ok: true, id: page.id });
  } catch (e) {
    console.error(e);
    return res.status(502).json({ error: "Could not save" });
  }
}
