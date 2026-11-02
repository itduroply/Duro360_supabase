-- Dealer Unlocking: files on a query or a reply.
--
-- An Approver may ask the Requester for a document, and the Requester may send
-- it back as a file with the reply. Each message can carry a few files.
--
-- Files are kept in a private bucket. Nobody reads or writes the bucket
-- directly: no storage policy is added, so only the credit-* functions (service
-- role) can. The functions check who may see a request before they hand out a
-- short-lived download link.

alter table public.requisition_query
  add column if not exists attachments jsonb not null default '[]'::jsonb;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'credit-attachments',
  'credit-attachments',
  false,
  10485760,
  array[
    'application/pdf',
    'image/jpeg',
    'image/png',
    'application/msword',
    'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    'application/vnd.ms-excel',
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'
  ]
)
on conflict (id) do nothing;
