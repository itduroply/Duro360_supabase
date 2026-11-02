// TEMPORARY. Test routing for complaint mail (see migration 20261203160000_complaint_test_route.sql).
//
// Call this before sending any complaint mail:
//
//   const to = await testMailTo(admin, complaint.id, "MANAGER", level);
//   const recipients = to ?? normalRecipients;   // null means: a normal complaint
//
// For a complaint filed by the test filer the answer is the only list of emails the mail may
// go to. It can be empty. Then send nothing: never fall back to the normal recipients.

import { adminClient } from "../credit/auth.ts";

type Admin = ReturnType<typeof adminClient>;
export type MailStage = "FILED" | "COORDINATOR" | "MANAGER" | "LEVEL" | "FACTORY" | "ACCOUNTS";

export async function testMailTo(admin: Admin, complaintId: string, stage: MailStage, level?: number | null): Promise<string[] | null> {
  const { data, error } = await admin.rpc("complaint_test_mail_to", {
    p_complaint: complaintId,
    p_stage: stage,
    p_level: level ?? null,
  });
  // If the check fails, send nothing rather than risk mailing a real person.
  if (error) throw new Error(`Test routing check failed: ${error.message}`);
  return data === null || data === undefined ? null : (data as string[]);
}
