-- The termite certificate is needed only when the nature of complaint is TERMITE.
-- BORER PROBLEMS no longer asks for it.
update public.complaint_natures
set needs_termite_certificate = false
where code = 'NAT-004' and needs_termite_certificate;
