// Files on a query or a reply of one requisition. They live in the private
// credit-attachments bucket, under a folder named by the requisition id.
//
// A message stores only { path, name, size, type } for each file. A download
// link is made when someone opens the request, and it expires after ten
// minutes, so a link that is copied does not stay useful.
//
// deno-lint-ignore no-explicit-any
type Admin = any;

export const BUCKET = "credit-attachments";
export const MAX_BYTES = 10 * 1024 * 1024;
export const MAX_FILES = 5;
export const ALLOWED_TYPES = [
  "application/pdf",
  "image/jpeg",
  "image/png",
  "application/msword",
  "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
  "application/vnd.ms-excel",
  "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
];

export type Attachment = { path: string; name: string; size: number; type: string };

// The files a caller says a message carries. Each one must be a file that was
// uploaded to this requisition's own folder, so a message cannot point at
// someone else's file.
export async function checkAttachments(
  admin: Admin,
  requisitionId: string,
  input: unknown,
): Promise<{ ok: true; list: Attachment[] } | { ok: false; error: string }> {
  if (input === undefined || input === null) return { ok: true, list: [] };
  if (!Array.isArray(input)) return { ok: false, error: "Attachments are not valid." };
  if (input.length > MAX_FILES) return { ok: false, error: `Attach at most ${MAX_FILES} files.` };
  if (input.length === 0) return { ok: true, list: [] };

  const { data: stored, error } = await admin.storage.from(BUCKET).list(requisitionId, { limit: 1000 });
  if (error) return { ok: false, error: error.message };
  const names = new Map((stored ?? []).map((o: { name: string; metadata?: { size?: number; mimetype?: string } }) => [o.name, o.metadata]));

  const list: Attachment[] = [];
  for (const item of input as Record<string, unknown>[]) {
    const path = String(item?.path ?? "");
    const file = path.slice(requisitionId.length + 1);
    if (!path.startsWith(`${requisitionId}/`) || file.includes("/") || !names.has(file)) {
      return { ok: false, error: "An attached file was not found. Attach it again." };
    }
    const meta = names.get(file) as { size?: number; mimetype?: string } | undefined;
    list.push({
      path,
      name: String(item?.name ?? file).slice(0, 200),
      size: Number(meta?.size ?? item?.size ?? 0),
      type: String(meta?.mimetype ?? item?.type ?? ""),
    });
  }
  return { ok: true, list };
}

// A new request has no id yet, so its files wait in drafts/<employee id>/ until
// the request is sent. Then they are moved into the request's own folder.
export const draftFolder = (employeeId: number) => `drafts/${employeeId}`;

export async function moveDraftAttachments(
  admin: Admin,
  employeeId: number,
  requisitionId: string,
  input: unknown,
): Promise<{ ok: true; list: Attachment[] } | { ok: false; error: string }> {
  if (input === undefined || input === null) return { ok: true, list: [] };
  if (!Array.isArray(input)) return { ok: false, error: "Attachments are not valid." };
  if (input.length > MAX_FILES) return { ok: false, error: `Attach at most ${MAX_FILES} files.` };
  if (input.length === 0) return { ok: true, list: [] };

  const folder = draftFolder(employeeId);
  const { data: stored, error } = await admin.storage.from(BUCKET).list(folder, { limit: 1000 });
  if (error) return { ok: false, error: error.message };
  const names = new Map((stored ?? []).map((o: { name: string; metadata?: { size?: number; mimetype?: string } }) => [o.name, o.metadata]));

  const list: Attachment[] = [];
  for (const item of input as Record<string, unknown>[]) {
    const path = String(item?.path ?? "");
    const file = path.slice(folder.length + 1);
    if (!path.startsWith(`${folder}/`) || file.includes("/") || !names.has(file)) {
      return { ok: false, error: "An attached file was not found. Attach it again." };
    }
    const meta = names.get(file) as { size?: number; mimetype?: string } | undefined;
    const target = `${requisitionId}/${file}`;
    const { error: moveError } = await admin.storage.from(BUCKET).move(path, target);
    if (moveError) return { ok: false, error: moveError.message };
    list.push({
      path: target,
      name: String(item?.name ?? file).slice(0, 200),
      size: Number(meta?.size ?? item?.size ?? 0),
      type: String(meta?.mimetype ?? item?.type ?? ""),
    });
  }
  return { ok: true, list };
}

// PDFs and images open in the browser tab; other files (Word, Excel) download.
const OPENS_IN_BROWSER = ["application/pdf", "image/jpeg", "image/png"];

// Adds a short-lived link to each file.
export async function signAttachments(admin: Admin, value: unknown) {
  const list = Array.isArray(value) ? (value as Attachment[]) : [];
  return await Promise.all(list.map(async (a) => {
    const options = OPENS_IN_BROWSER.includes(a.type) ? undefined : { download: a.name };
    const { data } = await admin.storage.from(BUCKET).createSignedUrl(a.path, 600, options);
    return { name: a.name, size: a.size, type: a.type, url: data?.signedUrl ?? null };
  }));
}
