CREATE OR REPLACE FUNCTION public.bb_bank_invoice_register_list_v4()
 RETURNS TABLE(transaction_id text, customer_id text, customer_name text, amount numeric, currency text, bank_name text, payer_identity_id bigint, payer_name text, status text, received_date date, created_at timestamp with time zone, used_payment_id text, invoice_currency text, approved_exchange_rate numeric)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not public.bb_is_admin() then raise exception 'Admin access required'; end if;
  return query
  select
    t.transaction_id,
    t.customer_id,
    c.customer_name,
    t.amount,
    t.currency,
    t.bank_name,
    t.payer_identity_id,
    t.payer_name,
    t.status,
    t.received_date,
    t.created_at,
    t.used_payment_id,
    coalesce(t.invoice_currency,t.currency),
    coalesce(t.approved_exchange_rate,1)
  from public.bb_verified_bank_transactions t
  left join public.customers c on c.customer_id=t.customer_id
  where t.status in ('AVAILABLE','USED')
  and (t.status='AVAILABLE' or t.transaction_id in (
    select u.transaction_id from public.bb_verified_bank_transactions u
    where u.status='USED' order by u.received_date desc,u.created_at desc,u.transaction_id desc limit 500
  ))
  order by case when t.status='AVAILABLE' then 0 else 1 end,
    t.received_date desc,t.created_at desc,t.transaction_id desc;
end
$function$
