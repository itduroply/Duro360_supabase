import { authenticatedUser, serveWithCors, adminClient, json } from "../_shared/credit/auth.ts";
import { ALLOWED_TYPES, BUCKET, MAX_BYTES, draftFolder } from "../_shared/credit/attachments.ts";

// Stores one file against a requisition and returns where it is. The file is
// only attached to a message when that message is sent (a query or a reply).
// The Requester of the request, or an Approver, may upload.
serveWithCors(async (request) => {
  if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);
  const caller = await authenticatedUser(request); if (!caller) return json({ error: "Unauthorized" }, 401);

  // Say why when the upload cannot be read, instead of the vague "choose a file".
  let parseError = "";
  const form = await request.formData().catch((e) => { parseError = String(e?.message ?? e); return null; });
  if (!form) {
    console.error("upload-attachment: formData failed", parseError, request.headers.get("content-type"), request.headers.get("content-length"));
    return json({ error: "The upload could not be read. Check the file and try again." }, 400);
  }
  const file = form.get("file");
  const requisitionId = String(form.get("requisitionId") ?? "");
  if (!file || typeof file === "string") {
    console.error("upload-attachment: no file part. keys:", [...form.keys()].join(","));
    return json({ error: "Choose a file to attach." }, 400);
  }
  if (file.size === 0) return json({ error: "This file is empty." }, 400);
  if (file.size > MAX_BYTES) return json({ error: "A file can be at most 10 MB." }, 400);
  if (!ALLOWED_TYPES.includes(file.type)) return json({ error: "Attach a PDF, an image (JPG or PNG), a Word file or an Excel file." }, 400);

  const admin = adminClient();
  const { data: profile } = await admin.from("employee_profile").select("employee_id, role_id, is_active").eq("auth_user_id", caller.id).maybeSingle();
  if (!profile?.is_active) return json({ error: "Profile not found." }, 404);
  const { data: role } = await admin.from("mst_role").select("role_name").eq("role_id", profile.role_id).maybeSingle();
  // With no requisition id the file is for a new request that is not sent yet.
  // Only a Requester starts one.
  let folder: string;
  if (requisitionId) {
    const { data: req } = await admin.from("requisition").select("requisition_id, requester_employee_id").eq("requisition_id", requisitionId).maybeSingle();
    if (!req) return json({ error: "Request not found." }, 404);
    const allowed = req.requester_employee_id === profile.employee_id || role?.role_name === "Approver";
    if (!allowed) return json({ error: "You cannot attach a file to this request." }, 403);
    folder = requisitionId;
  } else {
    if (role?.role_name !== "Requester") return json({ error: "Only requesters can attach a file to a new request." }, 403);
    folder = draftFolder(profile.employee_id);
  }

  // The stored name is made safe. The name the person sees is kept in the message.
  const safe = file.name.replace(/[^\w.\-]+/g, "_").slice(-120) || "file";
  const path = `${folder}/${crypto.randomUUID()}-${safe}`;
  const { error } = await admin.storage.from(BUCKET).upload(path, file, { contentType: file.type, upsert: false });
  if (error) return json({ error: error.message }, 500);

  return json({ path, name: file.name.slice(0, 200), size: file.size, type: file.type }, 201);
});
