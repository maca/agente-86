export function formatLocalNow(
  date: Date,
  timeZone = Intl.DateTimeFormat().resolvedOptions().timeZone || "UTC",
): string {
  const parts = new Intl.DateTimeFormat("en-US", {
    timeZone,
    calendar: "iso8601",
    numberingSystem: "latn",
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    minute: "2-digit",
    hourCycle: "h23",
    timeZoneName: "longOffset",
  }).formatToParts(date);
  const values = Object.fromEntries(parts.map((part) => [part.type, part.value]));
  const offset = values.timeZoneName === "GMT"
    ? "UTC+00:00"
    : values.timeZoneName!.replace(/^GMT/, "UTC");
  return `${values.year}-${values.month}-${values.day} ${values.hour}:${values.minute} (${timeZone}, ${offset})`;
}
