export const formatDateTime = (isoString: string | null | undefined) => {
  if (!isoString) return "-";
  const d = new Date(isoString);
  return (
    d.toLocaleDateString("ar-SA") +
    " " +
    d.toLocaleTimeString("ar-SA", { hour: "2-digit", minute: "2-digit" })
  );
};

// Amounts are typed by hand, so the same figure arrives as "120000",
// "120,000", "63155,32" or in Arabic-Indic digits. Treating every comma as a
// decimal point (the old behaviour) read "120,000" as 120 riyals — quietly
// slipping a request under the 50,000 committee threshold.
//
// Rules: Arabic-Indic digits become ASCII; when both "." and "," appear, the
// last one is the decimal point and the other groups thousands; a lone comma
// followed by exactly three digits groups thousands ("120,000"), any other
// lone comma is a decimal comma ("63155,32"); a dot is a decimal point unless
// it repeats ("1.200.000"). Anything that still isn't a number gives NaN.
export const parseAmount = (input: string | number | null | undefined): number => {
  if (typeof input === "number") return input;
  if (!input) return NaN;

  const s = String(input)
    .replace(/[٠-٩۰-۹]/g, (d) => {
      const code = d.charCodeAt(0);
      return String(code - (code >= 0x06f0 ? 0x06f0 : 0x0660));
    })
    .replace(/٫/g, ".") // Arabic decimal separator
    .replace(/[٬،]/g, ",") // Arabic thousands separator, Arabic comma
    .replace(/[^0-9.,]/g, "")
    .replace(/^[.,]+|[.,]+$/g, "");

  if (!s) return NaN;

  const dots = s.split(".").length - 1;
  const commas = s.split(",").length - 1;
  let decimal: "." | "," | null = null;

  if (dots > 0 && commas > 0) {
    decimal = s.lastIndexOf(".") > s.lastIndexOf(",") ? "." : ",";
  } else if (commas === 1) {
    decimal = s.length - s.indexOf(",") - 1 === 3 ? null : ",";
  } else if (dots === 1) {
    decimal = ".";
  }

  const normalized = decimal
    ? s.split(decimal === "." ? "," : ".").join("").replace(decimal, ".")
    : s.replace(/[.,]/g, "");

  const value = Number(normalized);
  return Number.isFinite(value) ? value : NaN;
};
