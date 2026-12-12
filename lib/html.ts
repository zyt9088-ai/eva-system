// Free-text fields (titles, notes, names) end up inside the HTML of the
// official notification emails. Without escaping, whoever types into those
// fields can inject markup — a fake "approved" banner or a phishing link —
// into a message that arrives from the system's own address.
const HTML_ESCAPES: Record<string, string> = {
  "&": "&amp;",
  "<": "&lt;",
  ">": "&gt;",
  '"': "&quot;",
  "'": "&#39;",
};

/** Escapes a value for safe interpolation into HTML text or a quoted attribute. */
export const escapeHtml = (value: unknown): string =>
  value === null || value === undefined
    ? ""
    : String(value).replace(/[&<>"']/g, (ch) => HTML_ESCAPES[ch]);
