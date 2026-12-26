-- Bank history: paginate the full admin-authorized register, never a truncated cache.
create or replace function public.bb_bank_invoice_register_page_v5(p_search text default '',p_status text default '',p_offset integer default 0,p_limit integer default 30)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare v_q text:=lower(btrim(coalesce(p_search,''))); v_status text:=upper(btrim(coalesce(p_status,''))); v_result jsonb;
begin
 if auth.uid() is null or not public.bb_is_admin() then raise exception 'Admin access required' using errcode='42501'; end if;
 if v_status not in ('','AVAILABLE','USED') or p_offset is null or p_offset<0 or p_limit is null or p_limit not between 1 and 200 or length(v_q)>256 then raise exception 'Invalid history search or page'; end if;
 with base as (
 select t.transaction_id,t.customer_id,c.customer_name,t.amount,t.currency,t.bank_name,t.payer_identity_id,t.payer_name,t.status,t.received_date,t.created_at,t.used_payment_id,coalesce(t.invoice_currency,t.currency) invoice_currency,coalesce(t.approved_exchange_rate,1) approved_exchange_rate
 from public.bb_verified_bank_transactions t left join public.customers c on c.customer_id=t.customer_id
 where t.status in ('AVAILABLE','USED')
 ), matched as (
 select b.* from base b where (v_status='' or b.status=v_status)
 and (v_q='' or strpos(lower(concat_ws(' ',b.customer_name,b.customer_id,b.transaction_id,b.bank_name,b.payer_name,b.used_payment_id,b.received_date::text)),v_q)>0
 or exists(select 1 from public.bb_bank_outlet_shares s join public.customers oc on oc.customer_id=s.customer_id where s.transaction_id=b.transaction_id and strpos(lower(concat_ws(' ',oc.customer_name,oc.customer_id)),v_q)>0))
 ), page as (
 select * from matched order by received_date desc nulls last,created_at desc,transaction_id desc offset p_offset limit p_limit
 )
 select jsonb_build_object('rows',coalesce((select jsonb_agg(to_jsonb(p) order by p.received_date desc nulls last,p.created_at desc,p.transaction_id desc) from page p),'[]'::jsonb),'total',(select count(*) from matched),'available',(select count(*) from base where status='AVAILABLE'),'used',(select count(*) from base where status='USED')) into v_result;
 return v_result;
end $$;
revoke all on function public.bb_bank_invoice_register_page_v5(text,text,integer,integer) from public,anon;
grant execute on function public.bb_bank_invoice_register_page_v5(text,text,integer,integer) to authenticated;
