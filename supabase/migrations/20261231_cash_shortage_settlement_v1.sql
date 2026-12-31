create table private.bb_cash_shortages (
 close_id text primary key references public.daily_cash_closes(close_id) on delete restrict,
 staff_id text not null references public.staff(staff_id),
 location_code text not null, location_name text not null,
 sale_from date not null, sale_to date not null check(sale_to>=sale_from),
 expected_usd numeric(14,2) not null check(expected_usd>=0),
 actual_usd numeric(14,2) not null check(actual_usd>=0),
 amount_usd numeric(14,2) not null check(amount_usd>0 and amount_usd=expected_usd-actual_usd),
 reason text not null check(length(btrim(reason)) between 1 and 1000),
 status text not null default 'PENDING_CLOSE' check(status in ('PENDING_CLOSE','OPEN','RECOVERABLE','SETTLED','REJECTED','ON_HOLD')),
 authorized_usd numeric(14,2) not null default 0 check(authorized_usd>=0 and authorized_usd<=amount_usd),
 settled_usd numeric(14,2) not null default 0 check(settled_usd>=0 and settled_usd<=authorized_usd),
 review_basis text, reviewed_by uuid, reviewed_at timestamptz,
 created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
alter table private.bb_cash_shortages enable row level security;
revoke all on private.bb_cash_shortages from public,anon,authenticated;
create index bb_cash_shortages_staff_status_idx on private.bb_cash_shortages(staff_id,status);
create table private.bb_cash_shortage_settlements (
 close_id text not null references private.bb_cash_shortages(close_id) on delete restrict,
 request_id bigint not null references public.staff_payment_requests(request_id) on delete restrict,
 amount_usd numeric(14,2) not null check(amount_usd>0),
 staff_id text not null, approved_by uuid not null, settled_at timestamptz not null default now(),
 primary key(close_id,request_id)
);
alter table private.bb_cash_shortage_settlements enable row level security;
revoke all on private.bb_cash_shortage_settlements from public,anon,authenticated;
create index bb_cash_shortage_settlements_request_idx on private.bb_cash_shortage_settlements(request_id);
alter table public.staff_payment_requests add column shortage_settlement_usd numeric(14,2) not null default 0,
 add column net_paid_amount numeric(14,2),
 add column shortage_settlements jsonb not null default '[]'::jsonb,
 add constraint bb_staff_payment_shortage_amounts_check check(shortage_settlement_usd>=0 and jsonb_typeof(shortage_settlements)='array' and (shortage_settlement_usd=0 or (currency='USD' and net_paid_amount>0 and net_paid_amount+shortage_settlement_usd=requested_amount)));
create function private.bb_record_cash_shortage_v1(p_close_id text,p_reason text) returns numeric
language plpgsql security definer set search_path='' as $$
declare c public.daily_cash_closes%rowtype; sid text; loc text; location_name text; day1 date; day2 date; due numeric; act numeric; reason text:=btrim(coalesce(p_reason,''));
begin
 if auth.uid() is null or not public.bb_is_active_user() then raise exception 'Active staff required'; end if;
 select * into c from public.daily_cash_closes where close_id=p_close_id for update;
 if not found or c.requested_by_user_id is distinct from auth.uid() or c.status<>'Pending' or c.close_method<>'Hand Cash to Accountant' or c.difference_usd>=-0.05 then raise exception 'Invalid shortage close'; end if;
 if length(reason) not between 1 and 1000 then raise exception 'Enter shortage explanation';end if;
 select min(i.salesperson_staff_id),min(i.location_code),min(i.invoice_date),max(i.invoice_date) into sid,loc,day1,day2 from public.daily_cash_close_invoices i where i.close_id=p_close_id;
 if sid is null or sid='' or loc is null or loc='' or day1 is null then raise exception 'Shortage must identify an eligible salesman and location'; end if;
 select coalesce(nullif(l.location_name,''),loc) into location_name from public.locations l where l.location_code=loc;
 due:=round(c.expected_usd,2); act:=round(c.actual_equivalent_usd,2);
 insert into private.bb_cash_shortages(close_id,staff_id,location_code,location_name,sale_from,sale_to,expected_usd,actual_usd,amount_usd,reason)
 values(p_close_id,sid,loc,coalesce(location_name,loc),day1,day2,due,act,due-act,reason);
 return due-act;
end $$;
revoke all on function private.bb_record_cash_shortage_v1(text,text) from public,anon,authenticated;

create function public.bb_cash_shortage_list_v1(p_staff_id text default null) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare ids text[]; v_admin boolean:=public.bb_is_admin(); result jsonb;
begin
 if auth.uid() is null or not public.bb_is_active_user() then raise exception 'Authentication required';end if;
 if v_admin and p_staff_id is not null then
   select array_agg(value) into ids from jsonb_array_elements_text(private.bb_staff_relation_identity_for_staff(p_staff_id)->'staffIds');
 elsif not v_admin then
   ids:=private.bb_staff_relation_current_staff_ids();
   if p_staff_id is not null and not(p_staff_id=any(coalesce(ids,array[]::text[]))) then raise exception 'Staff access denied'; end if;
 end if;
 select coalesce(jsonb_agg(jsonb_build_object('closeId',s.close_id,'staffId',s.staff_id,'staffName',st.staff_name,
 'location',s.location_name,'locationCode',s.location_code,'saleFrom',s.sale_from,'saleTo',s.sale_to,'amount',s.amount_usd,'settled',s.settled_usd,
 'remaining',s.amount_usd-s.settled_usd,'eligible',case when s.status='RECOVERABLE' then s.authorized_usd-s.settled_usd else 0 end,'status',s.status,'reason',s.reason,
 'reviewBasis',case when v_admin then s.review_basis else null end) order by s.sale_from desc,s.close_id desc),'[]'::jsonb)
 into result from private.bb_cash_shortages s join public.staff st on st.staff_id=s.staff_id
 where (v_admin and p_staff_id is null or s.staff_id=any(coalesce(ids,array[]::text[]))) and s.status not in ('REJECTED','PENDING_CLOSE');
 return jsonb_build_object('success',true,'shortages',result);
end $$;
revoke all on function public.bb_cash_shortage_list_v1(text) from public,anon;
grant execute on function public.bb_cash_shortage_list_v1(text) to authenticated;

create function public.bb_cash_shortage_review_v1(p_close_id text,p_authorized_usd numeric,p_basis text,p_action text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare s private.bb_cash_shortages%rowtype; basis text:=btrim(coalesce(p_basis,'')); action text:=upper(btrim(coalesce(p_action,''))); newstate text;
begin
 perform private.bb_staff_relation_require_admin();
 if not public.bb_is_active_user() then raise exception 'Active admin required';end if;
 select * into s from private.bb_cash_shortages where close_id=p_close_id for update;
 if not found or s.status not in ('OPEN','ON_HOLD','RECOVERABLE') or not exists(select 1 from public.daily_cash_closes c where c.close_id=p_close_id and c.status='Approved') then raise exception 'Shortage is not available for review';end if;
 if length(basis) not between 5 and 1000 then raise exception 'Document the investigation and lawful recovery authorization or hold reason';end if;
 if action='AUTHORIZE' then
   if p_authorized_usd is null or p_authorized_usd::text in ('NaN','Infinity','-Infinity') or p_authorized_usd<>round(p_authorized_usd,2) or p_authorized_usd<=s.settled_usd or p_authorized_usd>s.amount_usd then raise exception 'Authorized cumulative amount must exceed settled amount and not exceed shortage';end if;
   newstate:='RECOVERABLE';
 elsif action='HOLD' then newstate:='ON_HOLD';p_authorized_usd:=s.settled_usd;
 else raise exception 'Invalid review action';end if;
 update private.bb_cash_shortages set authorized_usd=p_authorized_usd,status=newstate,review_basis=basis,reviewed_by=auth.uid(),reviewed_at=now(),updated_at=now() where close_id=s.close_id;
 insert into public.bb_audit_log(actor_user_id,actor_staff_id,actor_name,module,action,record_type,record_id,reference_no,reason,before_state,after_state)
 values(auth.uid(),public.bb_actor_staff_id(),public.bb_actor_name(),'staff_relation','CASH_SHORTAGE_REVIEW','cash_shortage',s.close_id,s.close_id,basis,to_jsonb(s),jsonb_build_object('status',newstate,'authorizedUSD',p_authorized_usd));
 return jsonb_build_object('success',true,'closeId',s.close_id,'status',newstate);
end $$;
revoke all on function public.bb_cash_shortage_review_v1(text,numeric,text,text) from public,anon;
grant execute on function public.bb_cash_shortage_review_v1(text,numeric,text,text) to authenticated;

create function public.bb_staff_relation_admin_decide_payment_v3(p_request_id bigint,p_payment_method text,p_exchange_rate numeric,p_actual_cash_usd numeric,p_actual_cash_khr numeric,p_reference_no text,p_admin_note text,p_shortages jsonb,p_recovery_confirmed boolean) returns jsonb
language plpgsql security definer set search_path='' as $$
declare pr public.staff_payment_requests%rowtype; s private.bb_cash_shortages%rowtype; item jsonb; sid text; ids text[]; n numeric; total numeric:=0; net numeric; summary jsonb:='[]'; result jsonb; method text:=btrim(coalesce(p_payment_method,'')); ref text; cashusd text; cashkhr text;
begin
 perform private.bb_staff_relation_require_admin();
 if not public.bb_is_active_user() then raise exception 'Active admin required';end if;
 if jsonb_typeof(p_shortages) is distinct from 'array' or jsonb_array_length(p_shortages)>100 or jsonb_array_length(p_shortages)=0 or p_recovery_confirmed is distinct from true then raise exception 'Select shortages and confirm authorized recovery';end if;
 select * into pr from public.staff_payment_requests where request_id=p_request_id for update;
 if not found or pr.status<>'REQUESTED' or pr.currency<>'USD' then raise exception 'Pending USD staff payment required for USD shortage settlement';end if;
 if method not in ('Cash','Bank Transfer','ABA','Wing','Other') then raise exception 'Select payment method';end if;
 if method<>'Cash' and nullif(btrim(coalesce(p_reference_no,'')),'') is null then raise exception 'Enter bank/payment reference for the net payout';end if;
 select array_agg(value) into ids from jsonb_array_elements_text(private.bb_staff_relation_identity_for_staff(pr.staff_id)->'staffIds');
 if (select count(distinct value->>'closeId') from jsonb_array_elements(p_shortages))<>jsonb_array_length(p_shortages) then raise exception 'Missing or repeated shortage';end if;
 for item in select value from jsonb_array_elements(p_shortages) order by value->>'closeId' loop
   sid:=item->>'closeId'; n:=(item->>'amount')::numeric;
   if n is null or n::text in ('NaN','Infinity','-Infinity') or n<=0 or round(n,2)<>n then raise exception 'Invalid settlement amount';end if;
   select * into s from private.bb_cash_shortages where close_id=sid for update;
   if not found or s.status<>'RECOVERABLE' or not(s.staff_id=any(coalesce(ids,array[]::text[]))) or n>s.authorized_usd-s.settled_usd or not exists(select 1 from public.daily_cash_closes c where c.close_id=sid and c.status='Approved') then raise exception 'Shortage not authorized, unavailable, or belongs to another staff account';end if;
   total:=total+n;
   summary:=summary||jsonb_build_array(jsonb_build_object('closeId',sid,'saleFrom',s.sale_from,'saleTo',s.sale_to,'location',s.location_name,'locationCode',s.location_code,'amount',n,'originalAmount',s.amount_usd,'remaining',s.amount_usd-s.settled_usd-n));
 end loop;
 net:=pr.requested_amount-total;
 if net<=0 then raise exception 'Settlement must leave a positive lawful net payout';end if;
 if p_actual_cash_usd is null or p_actual_cash_khr is null or p_actual_cash_usd::text in ('NaN','Infinity','-Infinity') or p_actual_cash_khr::text in ('NaN','Infinity','-Infinity') or p_actual_cash_usd<0 or p_actual_cash_khr<0 or p_actual_cash_usd<>round(p_actual_cash_usd,2) or p_actual_cash_khr<>round(p_actual_cash_khr,0) or (p_actual_cash_khr>0 and (p_exchange_rate is null or p_exchange_rate<=0 or p_exchange_rate::text in ('NaN','Infinity','-Infinity'))) then raise exception 'Invalid actual cash or exchange rate';end if;
 if method='Cash' then
   perform private.bb_staff_relation_validate_cash_settlement('USD',net,p_actual_cash_usd,p_actual_cash_khr,p_exchange_rate);
 elsif p_actual_cash_usd<>0 or p_actual_cash_khr<>0 then raise exception 'Noncash payout must not include physical cash';end if;
 -- Persist the protected snapshot before the original paid-status trigger queues its receipt.
 update public.staff_payment_requests set shortage_settlement_usd=total,net_paid_amount=net,shortage_settlements=summary,
 approved_payment_method=method,approved_reference_no=nullif(btrim(coalesce(p_reference_no,'')),''),
 actual_cash_usd=case when method='Cash' then p_actual_cash_usd else 0 end,
 actual_cash_khr=case when method='Cash' then p_actual_cash_khr else 0 end,
 cash_exchange_rate=case when method='Cash' then p_exchange_rate else null end where request_id=p_request_id;
 -- The original approval records gross earned expense / clears the accrued payable.
 -- A distinct payment method prevents the legacy full-gross cash hook and avoids labeling an offset as cash.
 result:=public.bb_staff_relation_admin_decide_payment(p_request_id,'APPROVE','Staff Payment Settlement',1,p_reference_no,
 concat_ws(' | ',nullif(p_admin_note,''),'Gross payable USD '||pr.requested_amount||'; shortage offset USD '||total||'; actual net payout USD '||net||' via '||method));
 ref:='SPR-'||lpad(p_request_id::text,6,'0');
 if method='Cash' then
   if p_actual_cash_usd>0 then cashusd:=private.bb_staff_relation_daily_cash_out('USD',p_actual_cash_usd,1,'STAFF_PAYMENT','STAFF_PAYMENT_REQUEST_CASH',ref||'-USD',nullif(result->>'expenseId',''),null,'Net staff payout after authorized shortage settlement');end if;
   if p_actual_cash_khr>0 then cashkhr:=private.bb_staff_relation_daily_cash_out('KHR',p_actual_cash_khr,p_exchange_rate,'STAFF_PAYMENT','STAFF_PAYMENT_REQUEST_CASH',ref||'-KHR',nullif(result->>'expenseId',''),null,'Net staff payout after authorized shortage settlement');end if;
 end if;
 for item in select value from jsonb_array_elements(summary) loop
   sid:=item->>'closeId'; n:=(item->>'amount')::numeric;
   insert into private.bb_cash_shortage_settlements(close_id,request_id,amount_usd,staff_id,approved_by)
   select sid,p_request_id,n,staff_id,auth.uid() from private.bb_cash_shortages where close_id=sid;
   update private.bb_cash_shortages set settled_usd=settled_usd+n,status=case when settled_usd+n=amount_usd then 'SETTLED' when settled_usd+n=authorized_usd then 'OPEN' else 'RECOVERABLE' end,updated_at=now() where close_id=sid;
 end loop;
 insert into public.bb_audit_log(actor_user_id,actor_staff_id,actor_name,module,action,record_type,record_id,reference_no,reason,after_state)
 values(auth.uid(),public.bb_actor_staff_id(),public.bb_actor_name(),'staff_relation','CASH_SHORTAGE_SETTLEMENT','staff_payment_request',p_request_id::text,ref,'Authorized recovery recorded with net payment',jsonb_build_object('gross',pr.requested_amount,'net',net,'settlementUSD',total,'settlements',summary));
 return result||jsonb_build_object('netPaidAmount',net,'shortageSettlementUSD',total,'shortageSettlements',summary,'paymentMethod',method,'actualCashUSD',case when method='Cash' then p_actual_cash_usd else 0 end,'actualCashKHR',case when method='Cash' then p_actual_cash_khr else 0 end);
end $$;
revoke all on function public.bb_staff_relation_admin_decide_payment_v3(bigint,text,numeric,numeric,numeric,text,text,jsonb,boolean) from public,anon;
grant execute on function public.bb_staff_relation_admin_decide_payment_v3(bigint,text,numeric,numeric,numeric,text,text,jsonb,boolean) to authenticated;

CREATE OR REPLACE FUNCTION public.bb_dcc_create_request(p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_ids text[];
  v_count integer;
  v_expected numeric:=0;
  v_actual_usd numeric:=greatest(coalesce(nullif(trim(coalesce(p_payload->>'actualCashUSD','')),'')::numeric,0),0);
  v_actual_khr numeric:=greatest(coalesce(nullif(trim(coalesce(p_payload->>'actualCashKHR','')),'')::numeric,0),0);
  v_closing_rate numeric:=greatest(coalesce(nullif(trim(coalesce(p_payload->>'closingRate','')),'')::numeric,0),0);
  v_actual_equiv numeric:=0;
  v_diff numeric:=0;
  v_method text:=trim(coalesce(p_payload->>'closeMethod','Hand Cash to Accountant'));
  v_bank text:=nullif(trim(coalesce(p_payload->>'bankAccount','')),'');
  v_tx text:=nullif(trim(coalesce(p_payload->>'transactionId','')),'');
  v_deposit_rate numeric:=greatest(coalesce(nullif(trim(coalesce(p_payload->>'depositRate','')),'')::numeric,0),0);
  v_bank_usd numeric:=greatest(coalesce(nullif(trim(coalesce(p_payload->>'bankDepositUSD','')),'')::numeric,0),0);
  v_expected_bank numeric:=0;
  v_bank_diff numeric:=0;
  v_close_id text;
  v_staff_id text;
  v_user_name text;
  v_sale_date date;
  v_location text;
  v_sales_staff text;
  v_sales_name text;
  v_note text:=nullif(trim(coalesce(p_payload->>'note','')),'');
  r record;
  v_customer_refund_ids text[]; v_customer_refund_count int:=0; v_customer_refund_usd numeric:=0; v_customer_refund_khr numeric:=0; v_customer_refund_equiv numeric:=0;
  v_expense_ids text[]; v_expense_count integer:=0; v_expense_usd numeric:=0; v_expense_khr numeric:=0; v_expense_equiv numeric:=0;
  v_gross_usd numeric:=0; v_gross_khr numeric:=0; v_existing_refund_usd numeric:=0; v_existing_refund_khr numeric:=0;
  v_refund_ids text[]; v_refund_total numeric:=0; v_refund_count integer:=0; v_gross_expected numeric:=0;
begin
  if not public.bb_has_module_access('daily_cash_collection','create') then
    raise exception 'Daily Cash Collection create access denied';
  end if;

  select array_agg(distinct trim(value))
  into v_ids
  from jsonb_array_elements_text(coalesce(p_payload->'invoiceIds','[]'::jsonb))
  where nullif(trim(value),'') is not null;

  if coalesce(array_length(v_ids,1),0)=0 then raise exception 'Select at least one Cash transaction'; end if;

  with cp as (
    select p.invoice_id,min(p.payment_date) cash_date
    from public.payments p
    where p.invoice_id=any(v_ids)
      and lower(trim(coalesce(p.payment_method,'')))='cash'
      and lower(trim(coalesce(p.payment_source,'')))='invoice'
      and coalesce(p.amount,0)>0
      and upper(coalesce(p.currency,'USD')) in ('USD','KHR')
    group by p.invoice_id
  )
  select count(*),min(cp.cash_date),min(coalesce(i.location_code,'')),
         min(coalesce(i.salesperson_staff_id,'')),min(coalesce(i.salesperson_name_snapshot,''))
  into v_count,v_sale_date,v_location,v_sales_staff,v_sales_name
  from cp
  join public.invoices i on i.invoice_id=cp.invoice_id;

  if v_count<>array_length(v_ids,1) then
    raise exception 'One or more selected records do not contain an initial Cash payment';
  end if;

  if exists(
    select 1
    from public.invoices i
    where i.invoice_id=any(v_ids)
      and not public.bb_has_location_access(coalesce(i.location_code,''))
  ) then
    raise exception 'One or more invoice locations are not allowed for this user';
  end if;

  if (select count(distinct coalesce(i.location_code,'')) from public.invoices i where i.invoice_id=any(v_ids))<>1
  or (select count(distinct coalesce(i.salesperson_staff_id,'')) from public.invoices i where i.invoice_id=any(v_ids))<>1 then
    raise exception 'Selected Cash transactions must have the same Location and Salesperson';
  end if;

  if exists(
    select 1
    from public.daily_cash_close_invoices ci
    join public.daily_cash_closes c on c.close_id=ci.close_id
    where ci.invoice_id=any(v_ids)
      and lower(coalesce(c.status,'')) not in ('rejected','cancelled','canceled')
  ) or exists(
    select 1
    from public.daily_cash_request_invoices ri
    join public.daily_cash_requests rq on rq.request_id=ri.request_id
    where ri.invoice_id=any(v_ids)
      and lower(coalesce(rq.status,'')) not in ('rejected','cancelled','canceled')
  ) then
    raise exception 'One or more selected Cash transactions are already pending or closed';
  end if;

  for r in
    with cp as (
      select
        p.invoice_id,
        upper(coalesce(max(nullif(trim(p.currency),'')),'USD')) cash_currency,
        max(coalesce(p.exchange_rate,0)) cash_exchange_rate,
        sum(coalesce(p.amount,0)) cash_amount
      from public.payments p
      where p.invoice_id=any(v_ids)
        and lower(trim(coalesce(p.payment_method,'')))='cash'
        and lower(trim(coalesce(p.payment_source,'')))='invoice'
        and coalesce(p.amount,0)>0
        and upper(coalesce(p.currency,'USD')) in ('USD','KHR')
      group by p.invoice_id
    )
    select i.invoice_id,i.invoice_no,cp.cash_currency,cp.cash_exchange_rate,cp.cash_amount
    from cp
    join public.invoices i on i.invoice_id=cp.invoice_id
    order by i.invoice_no
    for update of i
  loop
    if r.cash_currency='KHR' then
      if coalesce(r.cash_exchange_rate,0)<=0 then
        raise exception 'Cash transaction for invoice % is missing Exchange Rate',r.invoice_no;
      end if;
      v_expected:=v_expected+(r.cash_amount/r.cash_exchange_rate);
    else
      v_expected:=v_expected+r.cash_amount;
    end if;
  end loop;

  -- Recheck after locking the invoice rows: simultaneous cash close requests must not reuse them.
  if exists(select 1 from public.daily_cash_close_invoices ci join public.daily_cash_closes c on c.close_id=ci.close_id where ci.invoice_id=any(v_ids) and lower(coalesce(c.status,'')) not in ('rejected','cancelled','canceled'))
    or exists(select 1 from public.daily_cash_request_invoices ri join public.daily_cash_requests rq on rq.request_id=ri.request_id where ri.invoice_id=any(v_ids) and lower(coalesce(rq.status,'')) not in ('rejected','cancelled','canceled')) then
    raise exception 'One or more selected Cash transactions are already pending or closed';
  end if;
  v_gross_expected:=v_expected;
  SELECT array_agg(DISTINCT trim(value)) INTO v_refund_ids
  FROM jsonb_array_elements_text(coalesce(p_payload->'refundIds','[]'::jsonb))
  WHERE nullif(trim(value),'') IS NOT NULL;
  IF coalesce(array_length(v_refund_ids,1),0)>0 THEN
    PERFORM 1 FROM public.bb_salesman_refund_deductions d
    WHERE d.refund_id=ANY(v_refund_ids) ORDER BY d.refund_id FOR UPDATE;
    SELECT count(*),coalesce(sum(d.amount_usd),0) INTO v_refund_count,v_refund_total
    FROM public.bb_salesman_refund_deductions d
    WHERE d.refund_id=ANY(v_refund_ids) AND d.status='AVAILABLE'
      AND d.location_code=v_location AND d.salesman_staff_id=v_sales_staff;
    IF v_refund_count<>array_length(v_refund_ids,1) THEN
      RAISE EXCEPTION 'Refund is unavailable or assigned to a different salesman/location';
    END IF;
    IF v_refund_total>v_expected+0.000001 THEN
      RAISE EXCEPTION 'Refund deductions cannot exceed selected gross cash collection';
    END IF;
    v_expected:=v_gross_expected-v_refund_total;
  END IF;

  if jsonb_typeof(coalesce(p_payload->'expenseIds','[]'::jsonb))<>'array' then raise exception 'Expense IDs must be an array';end if;
  select array_agg(distinct btrim(value)) into v_expense_ids from jsonb_array_elements_text(coalesce(p_payload->'expenseIds','[]'::jsonb)) where btrim(value)<>'';
  if coalesce(cardinality(v_expense_ids),0)>0 then
    if cardinality(v_expense_ids)>150 or cardinality(v_expense_ids)<>jsonb_array_length(p_payload->'expenseIds') then raise exception 'Invalid or repeated expense deduction';end if;
    perform 1 from private.bb_salesman_expense_deductions d where d.expense_id=any(v_expense_ids) order by d.expense_id for update;
    select count(*),coalesce(sum(d.amount) filter(where d.currency='USD'),0),coalesce(sum(d.amount) filter(where d.currency='KHR'),0)
     ,coalesce(sum(e.amount_usd),0)
    into v_expense_count,v_expense_usd,v_expense_khr,v_expense_equiv
    from private.bb_salesman_expense_deductions d
    join public.expenses e on e.expense_id=d.expense_id
    where d.expense_id=any(v_expense_ids) and d.status='AVAILABLE' and d.salesman_staff_id=v_sales_staff and d.location_code=v_location
      and e.status='PAID' and e.payment_method='Salesman Daily Sale Cash Collection' and e.amount=d.amount and e.currency=d.currency and e.expense_date=d.expense_date
      and e.amount_usd>0 and (e.currency='USD' and e.amount_usd=e.amount or e.currency='KHR' and e.exchange_rate>0 and e.amount_usd=round(e.amount/nullif(e.exchange_rate,0),2));
    if v_expense_count<>cardinality(v_expense_ids) then raise exception 'Expense is unavailable or belongs to a different salesman/location';end if;
  end if;
  if jsonb_typeof(coalesce(p_payload->'customerRefundIds','[]'::jsonb))<>'array' then raise exception 'Customer refund IDs must be an array';end if;
  select array_agg(distinct btrim(value)) into v_customer_refund_ids from jsonb_array_elements_text(coalesce(p_payload->'customerRefundIds','[]'::jsonb)) where btrim(value)<>'';
  if coalesce(cardinality(v_customer_refund_ids),0)>0 then
    if cardinality(v_customer_refund_ids)>150 or cardinality(v_customer_refund_ids)<>jsonb_array_length(p_payload->'customerRefundIds') then raise exception 'Invalid or repeated customer refund';end if;
    perform 1 from private.bb_customer_balance_refunds d where d.refund_id=any(v_customer_refund_ids) order by d.refund_id for update;
    select count(*),coalesce(sum(d.amount) filter(where d.currency='USD'),0),coalesce(sum(d.amount) filter(where d.currency='KHR'),0)
    into v_customer_refund_count,v_customer_refund_usd,v_customer_refund_khr
    from private.bb_customer_balance_refunds d where d.refund_id=any(v_customer_refund_ids) and d.status='AVAILABLE' and d.salesman_staff_id=v_sales_staff and d.location_code=v_location;
    if v_customer_refund_count<>cardinality(v_customer_refund_ids) then raise exception 'Customer refund is unavailable or belongs to a different salesman/location';end if;
    if exists(select 1 from private.bb_customer_balance_refunds d where d.refund_id=any(v_customer_refund_ids) and d.amount<>(select coalesce(sum(a.applied_bank_amount),0) from public.bb_bank_balance_allocations a where a.payment_source='REFUND' and a.payment_id=d.refund_id and a.reversed_at is null)) then raise exception 'Customer refund sources do not reconcile';end if;
  end if;
  if coalesce(cardinality(v_expense_ids),0)>0 or coalesce(cardinality(v_customer_refund_ids),0)>0 then
    select coalesce(sum(p.amount) filter(where upper(p.currency)='USD'),0),coalesce(sum(p.amount) filter(where upper(p.currency)='KHR'),0)
    into v_gross_usd,v_gross_khr from public.payments p where p.invoice_id=any(v_ids) and lower(trim(p.payment_method))='cash' and lower(trim(p.payment_source))='invoice' and p.amount>0;
    select coalesce(sum(rf.amount) filter(where rf.currency='USD'),0),coalesce(sum(rf.amount) filter(where rf.currency='KHR'),0)
    into v_existing_refund_usd,v_existing_refund_khr from public.bb_invoice_direct_refunds rf where rf.refund_id=any(v_refund_ids);
    if coalesce(cardinality(v_customer_refund_ids),0)>0 and (v_customer_refund_usd+v_existing_refund_usd>v_gross_usd or v_customer_refund_khr+v_existing_refund_khr>v_gross_khr) then raise exception 'Refund deductions cannot exceed selected sale cash in the same currency';end if;
    if v_customer_refund_khr>0 and v_closing_rate<=0 then raise exception 'Closing exchange rate required for KHR customer refunds';end if;
    v_customer_refund_equiv:=v_customer_refund_usd+case when v_customer_refund_khr>0 then v_customer_refund_khr/v_closing_rate else 0 end;
    if v_expense_equiv+v_customer_refund_equiv>v_expected+0.000001 then raise exception 'Deductions exceed remaining gross collection';end if;
    v_expected:=v_expected-v_expense_equiv-v_customer_refund_equiv;
  end if;
  if v_actual_khr>0 and v_closing_rate<=0 then raise exception 'Closing Exchange Rate is required'; end if;
  v_actual_equiv:=v_actual_usd+case when v_actual_khr>0 then v_actual_khr/v_closing_rate else 0 end;
  v_diff:=v_actual_equiv-v_expected;
  if v_diff::text in ('NaN','Infinity','-Infinity') or (abs(v_diff)>0.05 and not(v_diff< -0.05 and v_method='Hand Cash to Accountant' and coalesce(p_payload->>'allowShortage','false')='true' and length(btrim(coalesce(p_payload->>'shortageReason',''))) between 1 and 1000)) then raise exception 'Actual cash must match, or explicitly submit a handover shortage with an explanation';end if;

  if v_method not in ('Hand Cash to Accountant','Deposit to Company Bank') then raise exception 'Unsupported close method'; end if;
  if v_method='Deposit to Company Bank' then
    if v_bank is null or v_tx is null then raise exception 'Company Bank Account and Transaction ID are required'; end if;
    if exists(select 1 from public.daily_cash_closes where lower(trim(coalesce(bank_transaction_id,'')))=lower(v_tx)) then
      raise exception 'Transaction ID already exists';
    end if;
    if v_actual_khr>0 and v_deposit_rate<=0 then raise exception 'Deposit Exchange Rate is required'; end if;
    v_expected_bank:=v_actual_usd+case when v_actual_khr>0 then v_actual_khr/v_deposit_rate else 0 end;
    v_bank_diff:=v_bank_usd-v_expected_bank;
    if v_bank_usd<=0 or abs(v_bank_diff)>0.05 then
      raise exception 'Bank Deposit USD does not match collected cash at Deposit Exchange Rate';
    end if;
  end if;

  select au.staff_id,coalesce(s.staff_name,au.email)
  into v_staff_id,v_user_name
  from public.app_users au
  left join public.staff s on s.staff_id=au.staff_id
  where au.user_id=auth.uid() and au.active=true;

  v_close_id:=public.bb_next_prefixed_id('public.daily_cash_closes'::regclass,'close_id','DCC',6);

  insert into public.daily_cash_closes(
    close_id,close_date,requested_by_staff_id,requested_by_name_snapshot,requested_by_user_id,
    close_method,invoice_count,expected_usd,gross_expected_usd,salesman_refund_deduction_usd,actual_cash_usd,actual_cash_khr,closing_exchange_rate,
    actual_equivalent_usd,difference_usd,company_bank_account,bank_transaction_id,deposit_exchange_rate,
    bank_deposit_usd,expected_bank_usd,bank_difference_usd,status,note
  ) values (
    v_close_id,now(),v_staff_id,v_user_name,auth.uid(),
    v_method,v_count,v_expected,v_gross_expected,v_refund_total,v_actual_usd,v_actual_khr,v_closing_rate,
    v_actual_equiv,v_diff,case when v_method='Deposit to Company Bank' then v_bank else null end,
    case when v_method='Deposit to Company Bank' then v_tx else null end,
    case when v_method='Deposit to Company Bank' then v_deposit_rate else 0 end,
    case when v_method='Deposit to Company Bank' then v_bank_usd else 0 end,
    case when v_method='Deposit to Company Bank' then v_expected_bank else 0 end,
    case when v_method='Deposit to Company Bank' then v_bank_diff else 0 end,
    'Pending',v_note
  );

  insert into public.daily_cash_close_invoices(
    close_invoice_id,close_id,invoice_id,invoice_no_snapshot,invoice_date,customer_id,customer_name_snapshot,
    location_code,salesperson_staff_id,salesperson_name_snapshot,invoice_currency,invoice_exchange_rate,
    invoice_cash_amount,expected_usd
  )
  with cp as (
    select
      p.invoice_id,
      min(p.payment_date) cash_date,
      upper(coalesce(max(nullif(trim(p.currency),'')),'USD')) cash_currency,
      max(coalesce(p.exchange_rate,0)) cash_exchange_rate,
      sum(coalesce(p.amount,0)) cash_amount
    from public.payments p
    where p.invoice_id=any(v_ids)
      and lower(trim(coalesce(p.payment_method,'')))='cash'
      and lower(trim(coalesce(p.payment_source,'')))='invoice'
      and coalesce(p.amount,0)>0
      and upper(coalesce(p.currency,'USD')) in ('USD','KHR')
    group by p.invoice_id
  )
  select
    v_close_id||'-I'||lpad(row_number() over(order by i.invoice_no,i.invoice_id)::text,4,'0'),
    v_close_id,i.invoice_id,i.invoice_no,cp.cash_date,i.customer_id,i.customer_name_snapshot,
    i.location_code,i.salesperson_staff_id,i.salesperson_name_snapshot,cp.cash_currency,
    case when cp.cash_exchange_rate>0 then cp.cash_exchange_rate else i.exchange_rate end,
    cp.cash_amount,
    case when cp.cash_currency='KHR'
      then cp.cash_amount/nullif(case when cp.cash_exchange_rate>0 then cp.cash_exchange_rate else i.exchange_rate end,0)
      else cp.cash_amount
    end
  from cp
  join public.invoices i on i.invoice_id=cp.invoice_id;

  IF coalesce(array_length(v_refund_ids,1),0)>0 THEN
    UPDATE public.bb_salesman_refund_deductions d SET status='CLAIMED',close_id=v_close_id,updated_at=now()
    WHERE d.refund_id=ANY(v_refund_ids) AND d.status='AVAILABLE';
    IF (SELECT count(*) FROM public.bb_salesman_refund_deductions d WHERE d.close_id=v_close_id AND d.status='CLAIMED')<>array_length(v_refund_ids,1) THEN
      RAISE EXCEPTION 'Not all refund claims could be linked';
    END IF;
  END IF;

  if coalesce(cardinality(v_expense_ids),0)>0 then
    update private.bb_salesman_expense_deductions set status='CLAIMED',close_id=v_close_id,updated_at=now()
      where expense_id=any(v_expense_ids) and status='AVAILABLE';
    if (select count(*) from private.bb_salesman_expense_deductions where close_id=v_close_id and status='CLAIMED')<>cardinality(v_expense_ids) then raise exception 'Expense claim failed';end if;
    insert into private.bb_salesman_expense_close_snapshots(close_id,expense_id,description,expense_date,currency,amount,expense_exchange_rate,expense_amount_usd)
    select v_close_id,d.expense_id,d.description,d.expense_date,d.currency,d.amount,e.exchange_rate,e.amount_usd from private.bb_salesman_expense_deductions d join public.expenses e on e.expense_id=d.expense_id where d.close_id=v_close_id and d.status='CLAIMED';
    update public.daily_cash_closes set salesman_expense_deduction_usd=v_expense_equiv,salesman_expense_cash_usd=v_expense_usd,salesman_expense_cash_khr=v_expense_khr where close_id=v_close_id;
  end if;
  if coalesce(cardinality(v_customer_refund_ids),0)>0 then
    update private.bb_customer_balance_refunds set status='CLAIMED',close_id=v_close_id,updated_at=now()
      where refund_id=any(v_customer_refund_ids) and status='AVAILABLE';
    if (select count(*) from private.bb_customer_balance_refunds where close_id=v_close_id and status='CLAIMED')<>cardinality(v_customer_refund_ids) then raise exception 'Customer refund claim failed';end if;
    insert into private.bb_customer_balance_refund_close_snapshots(close_id,refund_id,customer_name,refund_date,currency,amount,sources)
    select v_close_id,d.refund_id,d.customer_name,d.refund_date,d.currency,d.amount,
      (select coalesce(jsonb_agg(jsonb_build_object('transactionId',a.transaction_id,'amount',a.applied_bank_amount) order by a.transaction_id),'[]'::jsonb) from public.bb_bank_balance_allocations a where a.payment_id=d.refund_id and a.payment_source='REFUND' and a.reversed_at is null)
    from private.bb_customer_balance_refunds d where d.close_id=v_close_id and d.status='CLAIMED';
    update public.daily_cash_closes set customer_balance_refund_usd=v_customer_refund_equiv,customer_balance_refund_cash_usd=v_customer_refund_usd,customer_balance_refund_cash_khr=v_customer_refund_khr where close_id=v_close_id;
  end if;
  if v_diff< -0.05 then perform private.bb_record_cash_shortage_v1(v_close_id,p_payload->>'shortageReason');end if;
  return jsonb_build_object(
    'shortageUSD',case when v_diff< -0.05 then round(v_expected,2)-round(v_actual_equiv,2) else 0 end,
    'customerRefundUSD',v_customer_refund_equiv,'customerRefundCashUSD',v_customer_refund_usd,'customerRefundCashKHR',v_customer_refund_khr,
    'expenseDeductionUSD',v_expense_equiv,'expenseCashUSD',v_expense_usd,'expenseCashKHR',v_expense_khr,
    'success',true,
    'closeId',v_close_id,
    'requestId',v_close_id,
    'invoiceCount',v_count,
    'expectedUSD',v_expected,
    'grossExpectedUSD',v_gross_expected,
    'salesmanRefundUSD',v_refund_total,
    'actualEquivalentUSD',v_actual_equiv,
    'differenceUSD',v_diff,
    'status','Pending'
  );
end;
$function$;


CREATE OR REPLACE FUNCTION public.bb_dcc_mobile_create_request(p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_ids text[];
  v_count integer;
  v_expected numeric:=0;
  v_actual_usd numeric:=greatest(coalesce(nullif(trim(coalesce(p_payload->>'actualCashUSD','')),'')::numeric,0),0);
  v_actual_khr numeric:=greatest(coalesce(nullif(trim(coalesce(p_payload->>'actualCashKHR','')),'')::numeric,0),0);
  v_closing_rate numeric:=greatest(coalesce(nullif(trim(coalesce(p_payload->>'closingRate','')),'')::numeric,0),0);
  v_actual_equiv numeric:=0;
  v_diff numeric:=0;
  v_method text:=trim(coalesce(p_payload->>'closeMethod','Hand Cash to Accountant'));
  v_bank text:=nullif(trim(coalesce(p_payload->>'bankAccount','')),'');
  v_tx text:=nullif(trim(coalesce(p_payload->>'transactionId','')),'');
  v_deposit_rate numeric:=greatest(coalesce(nullif(trim(coalesce(p_payload->>'depositRate','')),'')::numeric,0),0);
  v_bank_usd numeric:=greatest(coalesce(nullif(trim(coalesce(p_payload->>'bankDepositUSD','')),'')::numeric,0),0);
  v_expected_bank numeric:=0;
  v_bank_diff numeric:=0;
  v_close_id text;
  v_staff_id text;
  v_user_name text;
  v_sale_date date;
  v_location text;
  v_sales_staff text;
  v_sales_name text;
  v_note text:=nullif(trim(coalesce(p_payload->>'note','')),'');
  r record;
  v_customer_refund_ids text[]; v_customer_refund_count int:=0; v_customer_refund_usd numeric:=0; v_customer_refund_khr numeric:=0; v_customer_refund_equiv numeric:=0;
  v_expense_ids text[]; v_expense_count integer:=0; v_expense_usd numeric:=0; v_expense_khr numeric:=0; v_expense_equiv numeric:=0;
  v_gross_usd numeric:=0; v_gross_khr numeric:=0; v_existing_refund_usd numeric:=0; v_existing_refund_khr numeric:=0;
  v_refund_ids text[]; v_refund_total numeric:=0; v_refund_count integer:=0; v_gross_expected numeric:=0;
begin
  if auth.uid() is null or not public.bb_is_active_user() or not public.bb_dcc_mobile_has_access('create') then
    raise exception 'Daily Cash Collection create access denied';
  end if;

  select array_agg(distinct trim(value))
  into v_ids
  from jsonb_array_elements_text(coalesce(p_payload->'invoiceIds','[]'::jsonb))
  where nullif(trim(value),'') is not null;

  if coalesce(array_length(v_ids,1),0)=0 then raise exception 'Select at least one Cash transaction'; end if;

  with cp as (
    select p.invoice_id,min(p.payment_date) cash_date
    from public.payments p
    where p.invoice_id=any(v_ids)
      and lower(trim(coalesce(p.payment_method,'')))='cash'
      and lower(trim(coalesce(p.payment_source,'')))='invoice'
      and coalesce(p.amount,0)>0
      and upper(coalesce(p.currency,'USD')) in ('USD','KHR')
    group by p.invoice_id
  )
  select count(*),min(cp.cash_date),min(coalesce(i.location_code,'')),
         min(coalesce(i.salesperson_staff_id,'')),min(coalesce(i.salesperson_name_snapshot,''))
  into v_count,v_sale_date,v_location,v_sales_staff,v_sales_name
  from cp
  join public.invoices i on i.invoice_id=cp.invoice_id;

  if v_count<>array_length(v_ids,1) then
    raise exception 'One or more selected records do not contain an initial Cash payment';
  end if;

  -- Preserve mobile's existing all-location, paid Cash invoice scope.
  if exists(select 1 from public.invoices i where i.invoice_id=any(v_ids) and
    (lower(trim(coalesce(i.payment_method,'')))<>'cash' or coalesce(i.amount_paid,0)<=0 or upper(coalesce(i.currency,'USD')) not in ('USD','KHR'))) then raise exception 'Mobile Daily Cash can contain only paid Cash invoices'; end if;

  if (select count(distinct coalesce(i.location_code,'')) from public.invoices i where i.invoice_id=any(v_ids))<>1
  or (select count(distinct coalesce(i.salesperson_staff_id,'')) from public.invoices i where i.invoice_id=any(v_ids))<>1 then
    raise exception 'Selected Cash transactions must have the same Location and Salesperson';
  end if;

  if exists(
    select 1
    from public.daily_cash_close_invoices ci
    join public.daily_cash_closes c on c.close_id=ci.close_id
    where ci.invoice_id=any(v_ids)
      and lower(coalesce(c.status,'')) not in ('rejected','cancelled','canceled')
  ) or exists(
    select 1
    from public.daily_cash_request_invoices ri
    join public.daily_cash_requests rq on rq.request_id=ri.request_id
    where ri.invoice_id=any(v_ids)
      and lower(coalesce(rq.status,'')) not in ('rejected','cancelled','canceled')
  ) then
    raise exception 'One or more selected Cash transactions are already pending or closed';
  end if;

  for r in
    with cp as (
      select
        p.invoice_id,
        upper(coalesce(max(nullif(trim(p.currency),'')),'USD')) cash_currency,
        max(coalesce(p.exchange_rate,0)) cash_exchange_rate,
        sum(coalesce(p.amount,0)) cash_amount
      from public.payments p
      where p.invoice_id=any(v_ids)
        and lower(trim(coalesce(p.payment_method,'')))='cash'
        and lower(trim(coalesce(p.payment_source,'')))='invoice'
        and coalesce(p.amount,0)>0
        and upper(coalesce(p.currency,'USD')) in ('USD','KHR')
      group by p.invoice_id
    )
    select i.invoice_id,i.invoice_no,cp.cash_currency,cp.cash_exchange_rate,cp.cash_amount
    from cp
    join public.invoices i on i.invoice_id=cp.invoice_id
    order by i.invoice_no
    for update of i
  loop
    if r.cash_currency='KHR' then
      if coalesce(r.cash_exchange_rate,0)<=0 then
        raise exception 'Cash transaction for invoice % is missing Exchange Rate',r.invoice_no;
      end if;
      v_expected:=v_expected+(r.cash_amount/r.cash_exchange_rate);
    else
      v_expected:=v_expected+r.cash_amount;
    end if;
  end loop;

  -- Recheck after locking the invoice rows: simultaneous cash close requests must not reuse them.
  if exists(select 1 from public.daily_cash_close_invoices ci join public.daily_cash_closes c on c.close_id=ci.close_id where ci.invoice_id=any(v_ids) and lower(coalesce(c.status,'')) not in ('rejected','cancelled','canceled'))
    or exists(select 1 from public.daily_cash_request_invoices ri join public.daily_cash_requests rq on rq.request_id=ri.request_id where ri.invoice_id=any(v_ids) and lower(coalesce(rq.status,'')) not in ('rejected','cancelled','canceled')) then
    raise exception 'One or more selected Cash transactions are already pending or closed';
  end if;
  v_gross_expected:=v_expected;
  SELECT array_agg(DISTINCT trim(value)) INTO v_refund_ids
  FROM jsonb_array_elements_text(coalesce(p_payload->'refundIds','[]'::jsonb))
  WHERE nullif(trim(value),'') IS NOT NULL;
  IF coalesce(array_length(v_refund_ids,1),0)>0 THEN
    PERFORM 1 FROM public.bb_salesman_refund_deductions d
    WHERE d.refund_id=ANY(v_refund_ids) ORDER BY d.refund_id FOR UPDATE;
    SELECT count(*),coalesce(sum(d.amount_usd),0) INTO v_refund_count,v_refund_total
    FROM public.bb_salesman_refund_deductions d
    WHERE d.refund_id=ANY(v_refund_ids) AND d.status='AVAILABLE'
      AND d.location_code=v_location AND d.salesman_staff_id=v_sales_staff;
    IF v_refund_count<>array_length(v_refund_ids,1) THEN
      RAISE EXCEPTION 'Refund is unavailable or assigned to a different salesman/location';
    END IF;
    IF v_refund_total>v_expected+0.000001 THEN
      RAISE EXCEPTION 'Refund deductions cannot exceed selected gross cash collection';
    END IF;
    v_expected:=v_gross_expected-v_refund_total;
  END IF;

  if jsonb_typeof(coalesce(p_payload->'expenseIds','[]'::jsonb))<>'array' then raise exception 'Expense IDs must be an array';end if;
  select array_agg(distinct btrim(value)) into v_expense_ids from jsonb_array_elements_text(coalesce(p_payload->'expenseIds','[]'::jsonb)) where btrim(value)<>'';
  if coalesce(cardinality(v_expense_ids),0)>0 then
    if cardinality(v_expense_ids)>150 or cardinality(v_expense_ids)<>jsonb_array_length(p_payload->'expenseIds') then raise exception 'Invalid or repeated expense deduction';end if;
    perform 1 from private.bb_salesman_expense_deductions d where d.expense_id=any(v_expense_ids) order by d.expense_id for update;
    select count(*),coalesce(sum(d.amount) filter(where d.currency='USD'),0),coalesce(sum(d.amount) filter(where d.currency='KHR'),0)
     ,coalesce(sum(e.amount_usd),0)
    into v_expense_count,v_expense_usd,v_expense_khr,v_expense_equiv
    from private.bb_salesman_expense_deductions d
    join public.expenses e on e.expense_id=d.expense_id
    where d.expense_id=any(v_expense_ids) and d.status='AVAILABLE' and d.salesman_staff_id=v_sales_staff and d.location_code=v_location
      and e.status='PAID' and e.payment_method='Salesman Daily Sale Cash Collection' and e.amount=d.amount and e.currency=d.currency and e.expense_date=d.expense_date
      and e.amount_usd>0 and (e.currency='USD' and e.amount_usd=e.amount or e.currency='KHR' and e.exchange_rate>0 and e.amount_usd=round(e.amount/nullif(e.exchange_rate,0),2));
    if v_expense_count<>cardinality(v_expense_ids) then raise exception 'Expense is unavailable or belongs to a different salesman/location';end if;
  end if;
  if jsonb_typeof(coalesce(p_payload->'customerRefundIds','[]'::jsonb))<>'array' then raise exception 'Customer refund IDs must be an array';end if;
  select array_agg(distinct btrim(value)) into v_customer_refund_ids from jsonb_array_elements_text(coalesce(p_payload->'customerRefundIds','[]'::jsonb)) where btrim(value)<>'';
  if coalesce(cardinality(v_customer_refund_ids),0)>0 then
    if cardinality(v_customer_refund_ids)>150 or cardinality(v_customer_refund_ids)<>jsonb_array_length(p_payload->'customerRefundIds') then raise exception 'Invalid or repeated customer refund';end if;
    perform 1 from private.bb_customer_balance_refunds d where d.refund_id=any(v_customer_refund_ids) order by d.refund_id for update;
    select count(*),coalesce(sum(d.amount) filter(where d.currency='USD'),0),coalesce(sum(d.amount) filter(where d.currency='KHR'),0)
    into v_customer_refund_count,v_customer_refund_usd,v_customer_refund_khr
    from private.bb_customer_balance_refunds d where d.refund_id=any(v_customer_refund_ids) and d.status='AVAILABLE' and d.salesman_staff_id=v_sales_staff and d.location_code=v_location;
    if v_customer_refund_count<>cardinality(v_customer_refund_ids) then raise exception 'Customer refund is unavailable or belongs to a different salesman/location';end if;
    if exists(select 1 from private.bb_customer_balance_refunds d where d.refund_id=any(v_customer_refund_ids) and d.amount<>(select coalesce(sum(a.applied_bank_amount),0) from public.bb_bank_balance_allocations a where a.payment_source='REFUND' and a.payment_id=d.refund_id and a.reversed_at is null)) then raise exception 'Customer refund sources do not reconcile';end if;
  end if;
  if coalesce(cardinality(v_expense_ids),0)>0 or coalesce(cardinality(v_customer_refund_ids),0)>0 then
    select coalesce(sum(p.amount) filter(where upper(p.currency)='USD'),0),coalesce(sum(p.amount) filter(where upper(p.currency)='KHR'),0)
    into v_gross_usd,v_gross_khr from public.payments p where p.invoice_id=any(v_ids) and lower(trim(p.payment_method))='cash' and lower(trim(p.payment_source))='invoice' and p.amount>0;
    select coalesce(sum(rf.amount) filter(where rf.currency='USD'),0),coalesce(sum(rf.amount) filter(where rf.currency='KHR'),0)
    into v_existing_refund_usd,v_existing_refund_khr from public.bb_invoice_direct_refunds rf where rf.refund_id=any(v_refund_ids);
    if coalesce(cardinality(v_customer_refund_ids),0)>0 and (v_customer_refund_usd+v_existing_refund_usd>v_gross_usd or v_customer_refund_khr+v_existing_refund_khr>v_gross_khr) then raise exception 'Refund deductions cannot exceed selected sale cash in the same currency';end if;
    if v_customer_refund_khr>0 and v_closing_rate<=0 then raise exception 'Closing exchange rate required for KHR customer refunds';end if;
    v_customer_refund_equiv:=v_customer_refund_usd+case when v_customer_refund_khr>0 then v_customer_refund_khr/v_closing_rate else 0 end;
    if v_expense_equiv+v_customer_refund_equiv>v_expected+0.000001 then raise exception 'Deductions exceed remaining gross collection';end if;
    v_expected:=v_expected-v_expense_equiv-v_customer_refund_equiv;
  end if;
  if v_actual_khr>0 and v_closing_rate<=0 then raise exception 'Closing Exchange Rate is required'; end if;
  v_actual_equiv:=v_actual_usd+case when v_actual_khr>0 then v_actual_khr/v_closing_rate else 0 end;
  v_diff:=v_actual_equiv-v_expected;
  if v_diff::text in ('NaN','Infinity','-Infinity') or (abs(v_diff)>0.05 and not(v_diff< -0.05 and v_method='Hand Cash to Accountant' and coalesce(p_payload->>'allowShortage','false')='true' and length(btrim(coalesce(p_payload->>'shortageReason',''))) between 1 and 1000)) then raise exception 'Actual cash must match, or explicitly submit a handover shortage with an explanation';end if;

  if v_method not in ('Hand Cash to Accountant','Deposit to Company Bank') then raise exception 'Unsupported close method'; end if;
  if v_method='Deposit to Company Bank' then
    if v_bank is null or v_tx is null then raise exception 'Company Bank Account and Transaction ID are required'; end if;
    if exists(select 1 from public.daily_cash_closes where lower(trim(coalesce(bank_transaction_id,'')))=lower(v_tx)) then
      raise exception 'Transaction ID already exists';
    end if;
    if v_actual_khr>0 and v_deposit_rate<=0 then raise exception 'Deposit Exchange Rate is required'; end if;
    v_expected_bank:=v_actual_usd+case when v_actual_khr>0 then v_actual_khr/v_deposit_rate else 0 end;
    v_bank_diff:=v_bank_usd-v_expected_bank;
    if v_bank_usd<=0 or abs(v_bank_diff)>0.05 then
      raise exception 'Bank Deposit USD does not match collected cash at Deposit Exchange Rate';
    end if;
  end if;

  select au.staff_id,coalesce(s.staff_name,au.email)
  into v_staff_id,v_user_name
  from public.app_users au
  left join public.staff s on s.staff_id=au.staff_id
  where au.user_id=auth.uid() and au.active=true;

  v_close_id:=public.bb_next_prefixed_id('public.daily_cash_closes'::regclass,'close_id','DCC',6);

  insert into public.daily_cash_closes(
    close_id,close_date,requested_by_staff_id,requested_by_name_snapshot,requested_by_user_id,
    close_method,invoice_count,expected_usd,gross_expected_usd,salesman_refund_deduction_usd,actual_cash_usd,actual_cash_khr,closing_exchange_rate,
    actual_equivalent_usd,difference_usd,company_bank_account,bank_transaction_id,deposit_exchange_rate,
    bank_deposit_usd,expected_bank_usd,bank_difference_usd,status,note
  ) values (
    v_close_id,now(),v_staff_id,v_user_name,auth.uid(),
    v_method,v_count,v_expected,v_gross_expected,v_refund_total,v_actual_usd,v_actual_khr,v_closing_rate,
    v_actual_equiv,v_diff,case when v_method='Deposit to Company Bank' then v_bank else null end,
    case when v_method='Deposit to Company Bank' then v_tx else null end,
    case when v_method='Deposit to Company Bank' then v_deposit_rate else 0 end,
    case when v_method='Deposit to Company Bank' then v_bank_usd else 0 end,
    case when v_method='Deposit to Company Bank' then v_expected_bank else 0 end,
    case when v_method='Deposit to Company Bank' then v_bank_diff else 0 end,
    'Pending',v_note
  );

  insert into public.daily_cash_close_invoices(
    close_invoice_id,close_id,invoice_id,invoice_no_snapshot,invoice_date,customer_id,customer_name_snapshot,
    location_code,salesperson_staff_id,salesperson_name_snapshot,invoice_currency,invoice_exchange_rate,
    invoice_cash_amount,expected_usd
  )
  with cp as (
    select
      p.invoice_id,
      min(p.payment_date) cash_date,
      upper(coalesce(max(nullif(trim(p.currency),'')),'USD')) cash_currency,
      max(coalesce(p.exchange_rate,0)) cash_exchange_rate,
      sum(coalesce(p.amount,0)) cash_amount
    from public.payments p
    where p.invoice_id=any(v_ids)
      and lower(trim(coalesce(p.payment_method,'')))='cash'
      and lower(trim(coalesce(p.payment_source,'')))='invoice'
      and coalesce(p.amount,0)>0
      and upper(coalesce(p.currency,'USD')) in ('USD','KHR')
    group by p.invoice_id
  )
  select
    v_close_id||'-I'||lpad(row_number() over(order by i.invoice_no,i.invoice_id)::text,4,'0'),
    v_close_id,i.invoice_id,i.invoice_no,cp.cash_date,i.customer_id,i.customer_name_snapshot,
    i.location_code,i.salesperson_staff_id,i.salesperson_name_snapshot,cp.cash_currency,
    case when cp.cash_exchange_rate>0 then cp.cash_exchange_rate else i.exchange_rate end,
    cp.cash_amount,
    case when cp.cash_currency='KHR'
      then cp.cash_amount/nullif(case when cp.cash_exchange_rate>0 then cp.cash_exchange_rate else i.exchange_rate end,0)
      else cp.cash_amount
    end
  from cp
  join public.invoices i on i.invoice_id=cp.invoice_id;

  IF coalesce(array_length(v_refund_ids,1),0)>0 THEN
    UPDATE public.bb_salesman_refund_deductions d SET status='CLAIMED',close_id=v_close_id,updated_at=now()
    WHERE d.refund_id=ANY(v_refund_ids) AND d.status='AVAILABLE';
    IF (SELECT count(*) FROM public.bb_salesman_refund_deductions d WHERE d.close_id=v_close_id AND d.status='CLAIMED')<>array_length(v_refund_ids,1) THEN
      RAISE EXCEPTION 'Not all refund claims could be linked';
    END IF;
  END IF;

  if coalesce(cardinality(v_expense_ids),0)>0 then
    update private.bb_salesman_expense_deductions set status='CLAIMED',close_id=v_close_id,updated_at=now()
      where expense_id=any(v_expense_ids) and status='AVAILABLE';
    if (select count(*) from private.bb_salesman_expense_deductions where close_id=v_close_id and status='CLAIMED')<>cardinality(v_expense_ids) then raise exception 'Expense claim failed';end if;
    insert into private.bb_salesman_expense_close_snapshots(close_id,expense_id,description,expense_date,currency,amount,expense_exchange_rate,expense_amount_usd)
    select v_close_id,d.expense_id,d.description,d.expense_date,d.currency,d.amount,e.exchange_rate,e.amount_usd from private.bb_salesman_expense_deductions d join public.expenses e on e.expense_id=d.expense_id where d.close_id=v_close_id and d.status='CLAIMED';
    update public.daily_cash_closes set salesman_expense_deduction_usd=v_expense_equiv,salesman_expense_cash_usd=v_expense_usd,salesman_expense_cash_khr=v_expense_khr where close_id=v_close_id;
  end if;
  if coalesce(cardinality(v_customer_refund_ids),0)>0 then
    update private.bb_customer_balance_refunds set status='CLAIMED',close_id=v_close_id,updated_at=now()
      where refund_id=any(v_customer_refund_ids) and status='AVAILABLE';
    if (select count(*) from private.bb_customer_balance_refunds where close_id=v_close_id and status='CLAIMED')<>cardinality(v_customer_refund_ids) then raise exception 'Customer refund claim failed';end if;
    insert into private.bb_customer_balance_refund_close_snapshots(close_id,refund_id,customer_name,refund_date,currency,amount,sources)
    select v_close_id,d.refund_id,d.customer_name,d.refund_date,d.currency,d.amount,
      (select coalesce(jsonb_agg(jsonb_build_object('transactionId',a.transaction_id,'amount',a.applied_bank_amount) order by a.transaction_id),'[]'::jsonb) from public.bb_bank_balance_allocations a where a.payment_id=d.refund_id and a.payment_source='REFUND' and a.reversed_at is null)
    from private.bb_customer_balance_refunds d where d.close_id=v_close_id and d.status='CLAIMED';
    update public.daily_cash_closes set customer_balance_refund_usd=v_customer_refund_equiv,customer_balance_refund_cash_usd=v_customer_refund_usd,customer_balance_refund_cash_khr=v_customer_refund_khr where close_id=v_close_id;
  end if;
  if v_diff< -0.05 then perform private.bb_record_cash_shortage_v1(v_close_id,p_payload->>'shortageReason');end if;
  return jsonb_build_object(
    'shortageUSD',case when v_diff< -0.05 then round(v_expected,2)-round(v_actual_equiv,2) else 0 end,
    'customerRefundUSD',v_customer_refund_equiv,'customerRefundCashUSD',v_customer_refund_usd,'customerRefundCashKHR',v_customer_refund_khr,
    'expenseDeductionUSD',v_expense_equiv,'expenseCashUSD',v_expense_usd,'expenseCashKHR',v_expense_khr,
    'success',true,
    'closeId',v_close_id,
    'requestId',v_close_id,
    'invoiceCount',v_count,
    'expectedUSD',v_expected,
    'grossExpectedUSD',v_gross_expected,
    'salesmanRefundUSD',v_refund_total,
    'actualEquivalentUSD',v_actual_equiv,
    'differenceUSD',v_diff,
    'status','Pending'
  );
end;
$function$;


CREATE OR REPLACE FUNCTION public.bb_admin_approve_daily_cash(p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_id text:=trim(coalesce(p_payload->>'requestId',p_payload->>'closeId',''));
  v_close public.daily_cash_closes%rowtype;
  v_name text;
  v_deposit_id text;
  v_vault_id text;
begin
  if not public.bb_has_module_access('admin_work','approve') then
    raise exception 'Admin Work approval access denied';
  end if;

  select * into v_close from public.daily_cash_closes where close_id=v_id for update;
  if not found then raise exception 'Daily Cash request not found: %',v_id; end if;
  if lower(coalesce(v_close.status,'')) not in ('pending','processing') then
    raise exception 'Daily Cash request is no longer pending';
  end if;
  if abs(coalesce(v_close.difference_usd,0))>0.05 then
    if not public.bb_is_admin() or v_close.difference_usd>=-0.05 or v_close.close_method<>'Hand Cash to Accountant' or coalesce(p_payload->>'acceptShortage','false')<>'true' or not exists(select 1 from private.bb_cash_shortages s where s.close_id=v_id and s.status='PENDING_CLOSE' and s.amount_usd=round(v_close.expected_usd,2)-round(v_close.actual_equivalent_usd,2) for update) then raise exception 'Admin must explicitly accept the recorded cash shortage';end if;
  end if;

  select coalesce(s.staff_name,au.email) into v_name
  from public.app_users au left join public.staff s on s.staff_id=au.staff_id
  where au.user_id=auth.uid() and au.active=true;

  if v_close.close_method='Deposit to Company Bank' then
    if nullif(trim(coalesce(v_close.company_bank_account,'')),'') is null
       or nullif(trim(coalesce(v_close.bank_transaction_id,'')),'') is null then
      raise exception 'Company Bank Account and Transaction ID are required';
    end if;
    if abs(coalesce(v_close.bank_difference_usd,0))>0.05 then raise exception 'Bank deposit amount does not match'; end if;

    if exists(select 1 from public.company_deposits where lower(trim(coalesce(collection_transaction_id,'')))=lower(trim(v_close.bank_transaction_id))) then
      raise exception 'Transaction ID already exists';
    end if;

    v_deposit_id:=public.bb_next_prefixed_id('public.company_deposits'::regclass,'deposit_id','CDP',6);
    insert into public.company_deposits(
      deposit_id,source,daily_cash_close_id,payment_at,payment_method,collection_currency,collection_amount,
      collection_bank,collection_transaction_id,status,approved_by_name_snapshot,approved_by_user_id,approved_at,
      company_bank_account,deposit_reference,deposited_by_name_snapshot,deposited_by_user_id,deposited_at,deposit_note
    ) values (
      v_deposit_id,'Daily Cash Collection',v_close.close_id,now(),'Direct Company Deposit','USD',v_close.bank_deposit_usd,
      v_close.company_bank_account,v_close.bank_transaction_id,'Deposited',v_name,auth.uid(),now(),
      v_close.company_bank_account,v_close.bank_transaction_id,v_name,auth.uid(),now(),coalesce(v_close.note,'')
    );
  else
    v_vault_id:=public.bb_next_prefixed_id('public.cash_vault_ledger'::regclass,'vault_entry_id','VLT',6);
    insert into public.cash_vault_ledger(
      vault_entry_id,entry_at,entry_type,source,close_id,salesperson_staff_id,salesperson_name_snapshot,
      usd_amount,khr_amount,exchange_rate,usd_equivalent,note,admin_name_snapshot,admin_user_id
    ) values (
      v_vault_id,now(),'IN','Daily Cash',v_close.close_id,v_close.requested_by_staff_id,v_close.requested_by_name_snapshot,
      v_close.actual_cash_usd,v_close.actual_cash_khr,v_close.closing_exchange_rate,v_close.actual_equivalent_usd,
      coalesce(v_close.note,'Daily Cash accepted into Cash Vault'),v_name,auth.uid()
    );
  end if;

  update private.bb_cash_shortages set status='OPEN',updated_at=now() where close_id=v_id and status='PENDING_CLOSE';
  update public.daily_cash_closes
  set status='Approved',reviewed_by_name_snapshot=v_name,reviewed_by_user_id=auth.uid(),reviewed_at=now(),reject_reason=null
  where close_id=v_close.close_id;

  return jsonb_build_object(
    'success',true,'requestId',v_close.close_id,'closeId',v_close.close_id,'status','Approved','closeResult',case when v_close.difference_usd< -0.05 then 'Closed with Shortage' else 'Matched' end,
    'nextStage',case when v_close.close_method='Deposit to Company Bank' then 'Deposit History' else 'Cash Vault' end,
    'depositId',v_deposit_id,'vaultEntryId',v_vault_id,'approvedBy',v_name
  );
end;
$function$;


CREATE OR REPLACE FUNCTION public.bb_admin_reject_daily_cash(p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_id text:=trim(coalesce(p_payload->>'requestId',p_payload->>'closeId',''));
  v_reason text:=nullif(trim(coalesce(p_payload->>'reason','')),'');
  v_name text;
begin
  if not public.bb_has_module_access('admin_work','approve') then raise exception 'Admin Work approval access denied'; end if;
  if not exists(select 1 from public.daily_cash_closes where close_id=v_id and lower(coalesce(status,'')) in ('pending','processing') for update) then
    raise exception 'Daily Cash request is not pending';
  end if;
  select coalesce(s.staff_name,au.email) into v_name
  from public.app_users au left join public.staff s on s.staff_id=au.staff_id
  where au.user_id=auth.uid() and au.active=true;
  update private.bb_cash_shortages set status='REJECTED',updated_at=now() where close_id=v_id and status='PENDING_CLOSE';
  update public.daily_cash_closes
  set status='Rejected',reject_reason=v_reason,reviewed_by_name_snapshot=v_name,reviewed_by_user_id=auth.uid(),reviewed_at=now()
  where close_id=v_id;
  return jsonb_build_object('success',true,'requestId',v_id,'status','Rejected','reviewedBy',v_name);
end;
$function$;


CREATE OR REPLACE FUNCTION public.bb_admin_pending_daily_cash()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_rows jsonb;
begin
  if not public.bb_has_module_access('admin_work','view') then
    raise exception 'Admin Work access denied';
  end if;

  select coalesce(jsonb_agg(q.row_json order by q.close_date desc,q.close_id desc),'[]'::jsonb)
  into v_rows
  from (
    select c.close_date,c.close_id,
      jsonb_build_object(
        'requestId',c.close_id,
        'closeId',c.close_id,
        'requestDate',coalesce(c.close_date::text,c.created_at::text),
        'createdAt',c.created_at::text,
        'salesman',coalesce(c.requested_by_name_snapshot,''),
        'groupCount',1,
        'invoiceCount',coalesce(c.invoice_count,0),
        'cashUSD',coalesce(c.actual_cash_usd,0),
        'cashKHR',coalesce(c.actual_cash_khr,0),
        'expectedUSD',coalesce(c.expected_usd,0),
        'grossExpectedUSD',coalesce(nullif(c.gross_expected_usd,0),c.expected_usd,0),
        'invoiceRefundUSD',coalesce(c.salesman_refund_deduction_usd,0),
        'expenseDeductionUSD',c.salesman_expense_deduction_usd,
        'customerRefundUSD',c.customer_balance_refund_usd,
        'expenseLines',coalesce((select jsonb_agg(jsonb_build_object('expenseId',d.expense_id,'description',d.description,'date',d.expense_date,'currency',d.currency,'amount',d.amount) order by d.expense_date,d.expense_id) from private.bb_salesman_expense_close_snapshots d where d.close_id=c.close_id),'[]'::jsonb),
        'customerRefundLines',coalesce((select jsonb_agg(jsonb_build_object('refundId',d.refund_id,'customer',d.customer_name,'date',d.refund_date,'currency',d.currency,'amount',d.amount,'sources',d.sources) order by d.refund_date,d.refund_id) from private.bb_customer_balance_refund_close_snapshots d where d.close_id=c.close_id),'[]'::jsonb),
        'actualCashUSD',coalesce(c.actual_cash_usd,0),
        'actualCashKHR',coalesce(c.actual_cash_khr,0),
        'closingRate',coalesce(c.closing_exchange_rate,0),
        'actualEquivalentUSD',coalesce(c.actual_equivalent_usd,0),
        'differenceUSD',coalesce(c.difference_usd,0),
        'shortageUSD',coalesce((select s.amount_usd from private.bb_cash_shortages s where s.close_id=c.close_id and s.status='PENDING_CLOSE'),0),
        'shortageReason',coalesce((select s.reason from private.bb_cash_shortages s where s.close_id=c.close_id),''),
        'shortageStaffId',coalesce((select s.staff_id from private.bb_cash_shortages s where s.close_id=c.close_id),''),
        'closeMethod',coalesce(c.close_method,''),
        'bankAccount',coalesce(c.company_bank_account,''),
        'transactionId',coalesce(c.bank_transaction_id,''),
        'depositRate',coalesce(c.deposit_exchange_rate,0),
        'bankDepositUSD',coalesce(c.bank_deposit_usd,0),
        'expectedBankUSD',coalesce(c.expected_bank_usd,0),
        'bankDifferenceUSD',coalesce(c.bank_difference_usd,0),
        'status',coalesce(c.status,''),
        'note',coalesce(c.note,''),
        'invoices',coalesce((
          select jsonb_agg(jsonb_build_object(
            'invoiceId',ci.invoice_id,
            'invoiceNo',ci.invoice_no_snapshot,
            'invoiceDate',coalesce(ci.invoice_date::text,i.invoice_date::text),
            'customer',coalesce(ci.customer_name_snapshot,i.customer_name_snapshot,''),
            'salesperson',coalesce(ci.salesperson_name_snapshot,i.salesperson_name_snapshot,''),
            'locationCode',coalesce(ci.location_code,i.location_code,''),
            'originalInvoiceCurrency',coalesce(i.currency,ci.invoice_currency,'USD'),
            'originalInvoiceAmount',coalesce(i.grand_total,ci.invoice_cash_amount,0),
            'originalInvoiceUSD',case when upper(coalesce(i.currency,ci.invoice_currency,'USD'))='KHR' and coalesce(i.exchange_rate,ci.invoice_exchange_rate,0)>0
              then coalesce(i.grand_total,ci.invoice_cash_amount,0)/coalesce(i.exchange_rate,ci.invoice_exchange_rate)
              else coalesce(i.grand_total,ci.invoice_cash_amount,0) end,
            'originalInvoiceExchangeRate',coalesce(i.exchange_rate,ci.invoice_exchange_rate,0),
            'exchangeRate',coalesce(ci.invoice_exchange_rate,i.exchange_rate,0),
            'currency',coalesce(ci.invoice_currency,i.currency,'USD'),
            'amount',coalesce(ci.invoice_cash_amount,i.amount_paid,0),
            'expectedUSD',coalesce(ci.expected_usd,case when upper(coalesce(i.currency,'USD'))='KHR' and i.exchange_rate>0 then i.amount_paid/i.exchange_rate else i.amount_paid end)
          ) order by ci.invoice_no_snapshot)
          from public.daily_cash_close_invoices ci
          join public.invoices i on i.invoice_id=ci.invoice_id
          where ci.close_id=c.close_id
        ),'[]'::jsonb)
      ) row_json
    from public.daily_cash_closes c
    where lower(coalesce(c.status,'')) in ('pending','processing')
  ) q;

  return jsonb_build_object('success',true,'requests',v_rows,'access',public.bb_admin_work_access_profile());
end;
$function$;


CREATE OR REPLACE FUNCTION public.bb_dcc_closing_receipts_v1(p_receipt_id text DEFAULT ''::text, p_query text DEFAULT ''::text, p_offset integer DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v jsonb; v_count int;
begin
 if auth.uid() is null or not public.bb_is_active_user() or not (public.bb_has_module_access('daily_cash_collection','view') or public.bb_dcc_mobile_has_access('view')) then raise exception 'Daily Cash Collection access denied'; end if;
 if length(coalesce(p_query,''))>160 or length(coalesce(p_receipt_id,''))>100 or p_offset is null or p_offset<0 then raise exception 'Invalid receipt query'; end if;
 with combined as materialized (
  select s.request_id,s.actor_staff_id,s.created_at,s.result,s.result->'sales'->>'closeId' close_id
  from public.bb_salesman_combined_cash_submissions s
  where s.actor_user_id=auth.uid() or public.bb_is_admin()
 ), receipt_ids as (
  select coalesce(nullif(c.close_id,''),'CC-'||c.request_id::text) receipt_id,c.close_id,c.request_id,c.created_at submitted_at,c.actor_staff_id,c.result
  from combined c
  union all
  select d.close_id,d.close_id,null::uuid,d.close_date,d.requested_by_staff_id,null::jsonb
  from public.daily_cash_closes d
  where (d.requested_by_user_id=auth.uid() or public.bb_is_admin())
  and not exists(select 1 from public.bb_salesman_combined_cash_submissions s where s.result->'sales'->>'closeId'=d.close_id)
 ), eligible as (
  select r.*,d.requested_by_name_snapshot,d.close_method,d.status sales_status,d.actual_cash_usd,d.actual_cash_khr,d.closing_exchange_rate,d.salesman_refund_deduction_usd,d.bank_deposit_usd,d.expected_usd,
   coalesce(sales.salesman,'Not recorded') salesman,coalesce((select nullif(l.location_name,'') from public.locations l where l.location_code=coalesce(sales.location,r.result->>'locationCode','')),coalesce(sales.location,r.result->>'locationCode','')) location,
   coalesce(ar.statuses,'') ar_status,coalesce(ar.requested_by,'') ar_requested_by,
   coalesce((r.result->>'arAmountUSD')::numeric,0) ar_usd,coalesce((r.result->>'arAmountKHR')::numeric,0) ar_khr
  from receipt_ids r left join public.daily_cash_closes d on d.close_id=r.close_id
  left join lateral (
    select min(ci.salesperson_name_snapshot) salesman,min(ci.location_code) location from public.daily_cash_close_invoices ci where ci.close_id=r.close_id
  ) sales on true
  left join lateral (
    select string_agg(distinct coalesce(a.status,'Unknown'),', ' order by coalesce(a.status,'Unknown')) statuses,min(a.requested_by_name_snapshot) requested_by
    from jsonb_array_elements(coalesce(r.result->'receivables','[]'::jsonb)) q
    join public.ar_payment_requests a on a.request_id=q->>'requestId'
  ) ar on true
  where coalesce(p_receipt_id,'')='' or r.receipt_id=p_receipt_id
 ), page as (
  select * from eligible e where coalesce(trim(p_query),'')='' or position(lower(trim(p_query)) in lower(concat_ws(' ',e.receipt_id,e.salesman,e.location,e.requested_by_name_snapshot,e.ar_requested_by,e.submitted_at::date::text)))>0
  order by submitted_at desc nulls last,receipt_id desc offset p_offset limit 51
 ), numbered as (select *,row_number() over(order by submitted_at desc nulls last,receipt_id desc) rn from page)
 select coalesce(jsonb_agg(
  jsonb_build_object('receiptId',n.receipt_id,'submittedAt',n.submitted_at,'salesman',n.salesman,'location',n.location,
   'submittedBy',coalesce(nullif(n.requested_by_name_snapshot,''),nullif(n.ar_requested_by,''),n.actor_staff_id,''),
   'method',coalesce(n.close_method,'Old A/R cash'),'salesStatus',case when n.sales_status='Approved' and exists(select 1 from private.bb_cash_shortages s where s.close_id=n.close_id) then 'Closed with Shortage' else coalesce(n.sales_status,'') end,'arStatus',n.ar_status,
   'shortageUSD',coalesce((select s.amount_usd from private.bb_cash_shortages s where s.close_id=n.close_id and s.status<>'REJECTED'),0),
   'salesFrom',(select s.sale_from from private.bb_cash_shortages s where s.close_id=n.close_id),'salesTo',(select s.sale_to from private.bb_cash_shortages s where s.close_id=n.close_id),'salesExpectedUSD',coalesce(n.expected_usd,0),'shortageStatus',coalesce((select s.status from private.bb_cash_shortages s where s.close_id=n.close_id),''),
   'arPhysicalUSD',n.result->'arPhysicalUSD','arPhysicalKHR',n.result->'arPhysicalKHR','cashCounted',n.close_id is not null,'salesCashUSD',coalesce(n.actual_cash_usd,0),'salesCashKHR',coalesce(n.actual_cash_khr,0),
   'arUSD',n.ar_usd,'arKHR',n.ar_khr,'totalUSD',coalesce((n.result->>'physicalUSD')::numeric,coalesce(n.actual_cash_usd,0)+n.ar_usd),'totalKHR',coalesce((n.result->>'physicalKHR')::numeric,coalesce(n.actual_cash_khr,0)+n.ar_khr),
   'closingRate',coalesce(n.closing_exchange_rate,0),'refundUSD',coalesce(n.salesman_refund_deduction_usd,0),'bankDepositUSD',coalesce(n.bank_deposit_usd,0),
   'salesLines',case when coalesce(p_receipt_id,'')<>'' then coalesce((select jsonb_agg(jsonb_build_object('invoiceId',ci.invoice_id,'invoiceNo',ci.invoice_no_snapshot,'date',ci.invoice_date,'customer',ci.customer_name_snapshot,'currency',ci.invoice_currency,'amount',ci.invoice_cash_amount) order by ci.invoice_date,ci.invoice_no_snapshot,ci.invoice_id) from public.daily_cash_close_invoices ci where ci.close_id=n.close_id),'[]'::jsonb) else null end,
   'arLines',case when coalesce(p_receipt_id,'')<>'' then coalesce((select jsonb_agg(jsonb_build_object('invoiceId',aa.invoice_id,'invoiceNo',aa.invoice_no_snapshot,'date',ar.request_date,'requestId',ar.request_id,'status',ar.status,'customer',coalesce(snap.customers->aa.invoice_id->>'customer',case when ar.customer_id is not null then ar.customer_name_snapshot else 'Not captured in original receipt' end),'currency',aa.currency,'amount',aa.requested_amount) order by aa.invoice_no_snapshot,aa.invoice_id) from jsonb_array_elements(coalesce(n.result->'receivables','[]'::jsonb)) q join public.ar_payment_requests ar on ar.request_id=q->>'requestId' join public.ar_request_allocations aa on aa.request_id=ar.request_id left join private.bb_dcc_receipt_ar_snapshots_v1 snap on snap.request_id=n.request_id),'[]'::jsonb) else null end
  ) order by rn) filter(where rn<=50),'[]'::jsonb),count(*) into v,v_count from numbered n;
 return jsonb_build_object('success',true,'receipts',v,'hasMore',v_count>50);
end; $function$;


CREATE OR REPLACE FUNCTION public.bb_staff_relation_my_payment_history(p_limit integer DEFAULT 100)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare sid text; lim int; rowsj jsonb;
begin
  sid:=private.bb_staff_relation_require_current_staff();
  lim:=greatest(1,least(coalesce(p_limit,100),500));
  with x as (
    select pr.* from public.staff_payment_requests pr
    where pr.staff_id=sid and pr.status='PAID'
    order by pr.approved_at desc nulls last,pr.request_id desc limit lim
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'paidAt',x.approved_at,
    'historyType','PAYMENT_REQUEST',
    'referenceNo','SPR-'||lpad(x.request_id::text,6,'0'),
    'amount',coalesce(x.net_paid_amount,x.approved_amount),'grossAmount',x.approved_amount,'shortageSettlementUSD',x.shortage_settlement_usd,'shortageSettlements',x.shortage_settlements,
    'paymentMethod',coalesce(
      nullif(btrim(x.approved_payment_method),''),
      (select nullif(btrim(exp.payment_method),'')
       from public.expenses exp
       where exp.expense_id=x.expense_id
       limit 1),
      ''
    ),
    'currency',x.currency,
    'expenseId',coalesce(x.expense_id,''),
    'expenseIds',coalesce((
      select jsonb_agg(distinct e.expense_id) filter(where e.expense_id is not null)
      from public.staff_payment_request_items ri
      join public.staff_payment_earnings e on e.earning_id=ri.earning_id
      where ri.request_id=x.request_id
    ),'[]'::jsonb),
    'status',x.status,
    'detail',jsonb_build_object(
      'requestId',x.request_id,'requestedAt',x.requested_at,'approvedAt',x.approved_at,
      'items',(select coalesce(jsonb_agg(jsonb_build_object(
        'earningId',e.earning_id,'earningType',e.earning_type,'sourceRole',coalesce(e.source_role,''),
        'sourceDate',e.source_date,'salaryMonth',e.salary_month,'locationCode',coalesce(e.location_code,''),
        'batchId',coalesce(e.batch_id,''),'sourceReference',coalesce(e.source_reference,''),
        'baseAmount',e.base_amount,'grossAmount',e.gross_amount,'deductionAmount',e.deduction_amount,
        'amount',ri.amount,'expenseId',coalesce(e.expense_id,'')
      ) order by e.source_date,e.earning_id),'[]'::jsonb)
      from public.staff_payment_request_items ri
      join public.staff_payment_earnings e on e.earning_id=ri.earning_id
      where ri.request_id=x.request_id)
    )
  ) order by x.approved_at desc nulls last,x.request_id desc),'[]'::jsonb)
  into rowsj from x;
  return jsonb_build_object('success',true,'payments',rowsj);
end;
$function$;


CREATE OR REPLACE FUNCTION public.bb_staff_relation_admin_view(p_staff_id text, p_from date DEFAULT NULL::date, p_to date DEFAULT NULL::date, p_salary_month date DEFAULT NULL::date, p_limit integer DEFAULT 200)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_ident jsonb; v_primary text; v_ids text[]; v_staff record; v_month date; v_salary numeric; v_advance numeric; v_remaining numeric; v_request_date date;
  v_from date:=coalesce(p_from,current_date-365); v_to date:=coalesce(p_to,current_date); v_lim int:=greatest(1,least(coalesce(p_limit,200),500));
  v_id text; v_special_month date; v_special_last date; v_special_first date;
  v_available jsonb; v_pending jsonb; v_payhist jsonb; v_leavehist jsonb; v_advancehist jsonb; v_linked jsonb;
begin
  if not public.bb_is_admin() then raise exception 'Only BIG BROTHER Admin can view all Staff Relation accounts'; end if;
  if v_to<v_from then raise exception 'Date To cannot be before Date From'; end if;

  v_ident:=private.bb_staff_relation_identity_for_staff(p_staff_id);
  v_primary:=v_ident->>'primaryStaffId';
  select coalesce(array_agg(value::text),array[]::text[]) into v_ids from jsonb_array_elements_text(v_ident->'staffIds');

  select s.staff_id,s.staff_name,s.staff_code,s.department_code,s.position,s.start_date,s.status into v_staff
  from public.staff s where s.staff_id=v_primary limit 1;
  if not found then raise exception 'Primary Staff not found'; end if;

  v_month:=date_trunc('month',coalesce(p_salary_month,current_date))::date;

  foreach v_id in array v_ids loop
    perform private.bb_staff_relation_sync_sales_incentive(v_id,v_from,v_to);
    perform private.bb_staff_relation_sync_driver_allowance(v_id,v_from,v_to);
  end loop;
  perform private.bb_staff_relation_sync_salary_month(v_primary,v_month);
  perform private.bb_staff_relation_sync_due_salary_months(v_primary);
  v_special_last:=(date_trunc('month',current_date)::date-interval '1 month')::date;
  v_special_first:=(v_special_last-interval '11 months')::date;
  v_special_month:=v_special_first;
  while v_special_month<=v_special_last loop
    perform private.bb_staff_relation_sync_special_allowance_month(v_primary,v_special_month);
    v_special_month:=(v_special_month+interval '1 month')::date;
  end loop;

  v_salary:=coalesce(public.bb_staff_relation_salary_for_month(v_primary,v_month),0);
  v_advance:=coalesce(public.bb_staff_relation_salary_advance_total(v_primary,v_month),0);
  v_remaining:=greatest(0,v_salary-v_advance);
  v_request_date:=public.bb_staff_relation_salary_request_date(v_month);

  select coalesce(jsonb_agg(jsonb_build_object(
    'staffId',s.staff_id,'staffName',s.staff_name,'staffCode',s.staff_code,'position',coalesce(s.position,''),
    'departmentCode',s.department_code,'isPrimary',s.staff_id=v_primary
  ) order by case when s.staff_id=v_primary then 0 else 1 end,s.staff_id),'[]'::jsonb)
  into v_linked from public.staff s where s.staff_id=any(v_ids);

  select coalesce(jsonb_agg(jsonb_build_object(
    'earningId',e.earning_id,'sourceStaffId',e.staff_id,'earningType',e.earning_type,'sourceRole',coalesce(e.source_role,''),
    'sourceDate',e.source_date,'salaryMonth',e.salary_month,'locationCode',coalesce(e.location_code,''),'batchId',coalesce(e.batch_id,''),
    'sourceReference',coalesce(e.source_reference,''),'baseAmount',e.base_amount,'ratePercent',e.rate_percent,
    'grossAmount',e.gross_amount,'deductionAmount',e.deduction_amount,'amount',e.earning_amount,'currency',e.currency,
    'status',e.status,'snapshot',e.snapshot_json
  ) order by e.source_date desc,e.earning_id desc),'[]'::jsonb)
  into v_available from public.staff_payment_earnings e
  where e.staff_id=any(v_ids) and e.status='AVAILABLE' and e.earning_amount>0;

  select coalesce(jsonb_agg(jsonb_build_object(
    'requestId',pr.request_id,'requestNo','SPR-'||lpad(pr.request_id::text,6,'0'),'requestedAmount',pr.requested_amount,
    'currency',pr.currency,'status',pr.status,'requestedAt',pr.requested_at,
    'items',(select coalesce(jsonb_agg(jsonb_build_object(
      'earningId',e.earning_id,'sourceStaffId',e.staff_id,'earningType',e.earning_type,'sourceRole',coalesce(e.source_role,''),
      'sourceDate',e.source_date,'salaryMonth',e.salary_month,'locationCode',coalesce(e.location_code,''),'batchId',coalesce(e.batch_id,''),
      'sourceReference',coalesce(e.source_reference,''),'baseAmount',e.base_amount,'grossAmount',e.gross_amount,
      'deductionAmount',e.deduction_amount,'amount',ri.amount
    ) order by e.source_date,e.earning_id),'[]'::jsonb)
    from public.staff_payment_request_items ri join public.staff_payment_earnings e on e.earning_id=ri.earning_id
    where ri.request_id=pr.request_id)
  ) order by pr.requested_at desc),'[]'::jsonb)
  into v_pending from public.staff_payment_requests pr
  where pr.staff_id=v_primary and pr.status='REQUESTED';

  with x as (
    select * from public.staff_payment_requests pr
    where pr.staff_id=v_primary and pr.status='PAID'
    order by pr.approved_at desc nulls last,pr.request_id desc limit v_lim
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'paidAt',x.approved_at,
    'historyType','PAYMENT_REQUEST',
    'referenceNo','SPR-'||lpad(x.request_id::text,6,'0'),
    'amount',coalesce(x.net_paid_amount,x.approved_amount),'grossAmount',x.approved_amount,'shortageSettlementUSD',x.shortage_settlement_usd,'shortageSettlements',x.shortage_settlements,
    'paymentMethod',coalesce(
      nullif(btrim(x.approved_payment_method),''),
      (select nullif(btrim(exp.payment_method),'')
       from public.expenses exp
       where exp.expense_id=x.expense_id
       limit 1),
      ''
    ),
    'currency',x.currency,
    'expenseId',coalesce(x.expense_id,''),
    'expenseIds',coalesce((
      select jsonb_agg(distinct e.expense_id) filter(where e.expense_id is not null)
      from public.staff_payment_request_items ri
      join public.staff_payment_earnings e on e.earning_id=ri.earning_id
      where ri.request_id=x.request_id
    ),'[]'::jsonb),
    'status',x.status,
    'detail',jsonb_build_object(
      'requestId',x.request_id,'requestedAt',x.requested_at,'approvedAt',x.approved_at,'currency',x.currency,
      'items',(select coalesce(jsonb_agg(jsonb_build_object(
        'earningId',e.earning_id,'earningType',e.earning_type,'sourceRole',coalesce(e.source_role,''),
        'sourceDate',e.source_date,'salaryMonth',e.salary_month,'locationCode',coalesce(e.location_code,''),
        'batchId',coalesce(e.batch_id,''),'sourceReference',coalesce(e.source_reference,''),
        'baseAmount',e.base_amount,'grossAmount',e.gross_amount,'deductionAmount',e.deduction_amount,
        'amount',ri.amount,'expenseId',coalesce(e.expense_id,'')
      ) order by e.source_date,e.earning_id),'[]'::jsonb)
      from public.staff_payment_request_items ri
      join public.staff_payment_earnings e on e.earning_id=ri.earning_id
      where ri.request_id=x.request_id)
    )
  ) order by x.approved_at desc nulls last,x.request_id desc),'[]'::jsonb)
  into v_payhist from x;

  select coalesce(jsonb_agg(jsonb_build_object(
    'leaveRequestId',x.leave_request_id,'requestNo','LVR-'||lpad(x.leave_request_id::text,6,'0'),
    'leaveFrom',x.leave_from,'leaveTo',x.leave_to,'leaveDays',x.leave_days,'reason',coalesce(x.reason,''),
    'status',x.status,'adminNote',coalesce(x.admin_note,''),'requestedAt',x.requested_at,'decidedAt',x.decided_at
  ) order by x.requested_at desc,x.leave_request_id desc),'[]'::jsonb)
  into v_leavehist
  from (select * from public.staff_leave_requests lr where lr.staff_id=v_primary order by lr.requested_at desc,lr.leave_request_id desc limit v_lim) x;

  select coalesce(jsonb_agg(jsonb_build_object(
    'advanceRequestId',x.advance_request_id,'requestNo','SAR-'||lpad(x.advance_request_id::text,6,'0'),
    'salaryMonth',x.salary_month,'requestedAmount',x.requested_amount,'approvedAmount',x.approved_amount,
    'currency',x.currency,'reason',coalesce(x.reason,''),'status',x.status,'adminNote',coalesce(x.admin_note,''),
    'paymentMethod',coalesce(x.approved_payment_method,''),'referenceNo',coalesce(x.approved_reference_no,''),
    'exchangeRate',x.approved_exchange_rate,'expenseId',coalesce(x.expense_id,''),
    'expenseCreated',x.expense_id is not null,
    'accountingRule','SALARY_ADVANCE_REDUCES_REMAINING_ONLY',
    'requestedAt',x.requested_at,'decidedAt',x.decided_at
  ) order by x.requested_at desc,x.advance_request_id desc),'[]'::jsonb)
  into v_advancehist
  from (select * from public.staff_salary_advance_requests ar where ar.staff_id=v_primary order by ar.requested_at desc,ar.advance_request_id desc limit v_lim) x;

  return jsonb_build_object(
    'success',true,'adminView',true,
    'staff',jsonb_build_object('staffId',v_staff.staff_id,'staffName',v_staff.staff_name,'staffCode',v_staff.staff_code,
      'departmentCode',v_staff.department_code,'position',v_staff.position,'startDate',v_staff.start_date,'status',v_staff.status),
    'linkedStaff',v_linked,
    'salary',jsonb_build_object('salaryMonth',v_month,'grossSalary',v_salary,'approvedAdvances',v_advance,
      'remainingSalary',v_remaining,'requestDate',v_request_date,'requestOpen',current_date>=v_request_date),
    'available',v_available,'pendingPaymentRequests',v_pending,'paymentHistory',v_payhist,
    'leaveHistory',v_leavehist,'advanceHistory',v_advancehist
  );
end;
$function$;

CREATE OR REPLACE FUNCTION public.bb_dcc_combined_cash_request_v1(p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_request_id uuid;
 v_request_text text:=trim(coalesce(p_payload->>'requestId',''));
 v_actor uuid:=auth.uid();
 v_staff text;
 v_mode text:=lower(trim(coalesce(p_payload->>'sourceMode','desktop')));
 v_existing public.bb_salesman_combined_cash_submissions%rowtype;
 v_fingerprint text:=md5(p_payload::text);
 v_sales jsonb:=coalesce(p_payload->'sales','{}'::jsonb);
 v_sale_ids jsonb:=coalesce(v_sales->'invoiceIds','[]'::jsonb);
 v_ar jsonb:=coalesce(p_payload->'arEntries','[]'::jsonb);
 v_ar_entry jsonb;
 v_inv public.invoices%rowtype;
 v_invoice_id text;
 v_invoice_ids text[]:='{}'::text[];
 v_amount numeric;
 v_sale_count integer;
 v_ar_count integer;
 v_location text;
 v_expected_location text;
 v_ar_locations text[]:=ARRAY[]::text[];
 v_full_usd text[]:='{}'::text[];
 v_full_khr text[]:='{}'::text[];
 v_partial jsonb:='[]'::jsonb;
 v_partial_item jsonb;
 v_result jsonb;
 v_sale_result jsonb:=null;
 v_ar_result jsonb;
 v_ar_results jsonb:='[]'::jsonb;
 v_total_usd numeric:=0;
 v_total_khr numeric:=0;
 v_report_date date:=(now() at time zone 'Asia/Phnom_Penh')::date;
 v_note text;
 v_usd numeric; v_khr numeric; v_rate numeric; v_ausd numeric; v_akhr numeric;
 v_counted jsonb:='{}';
begin
 if v_actor is null or not public.bb_is_active_user() then raise exception 'Signed-in active BIG BROTHER staff required'; end if;
 if v_request_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
 then raise exception 'Combined cash submission requires a valid unique request ID';end if;
 v_request_id:=v_request_text::uuid;
 if jsonb_typeof(v_sale_ids)<>'array' or jsonb_typeof(v_ar)<>'array' then raise exception 'Invalid combined cash list';end if;
 v_sale_count:=jsonb_array_length(v_sale_ids);
 v_ar_count:=jsonb_array_length(v_ar);
 if v_sale_count>150 or v_ar_count>40 or (v_sale_count=0 and v_ar_count=0)
 then raise exception 'Select at least one cash item (maximum 150 sales and 40 receivables)'; end if;
 if v_mode not in ('desktop','mobile') then raise exception 'Invalid Daily Cash mode';end if;
 if (v_sale_count>0 or v_ar_count>0) and ((v_mode='desktop' and not public.bb_has_module_access('daily_cash_collection','create'))
   or (v_mode='mobile' and not public.bb_dcc_mobile_has_access('create')))
 then raise exception 'Daily Cash Collection create access required';end if;
 if v_ar_count>0 and
   not (public.bb_dcc_mobile_has_access('create') and
 (public.bb_has_module_access('route.ar-all','create') or public.bb_has_module_access('route.ar-your','view')
 or public.bb_has_module_access('route.sales-support-your-receivable','view')))
 then raise exception 'Accounts Receivable request access required';end if;
 select au.staff_id into v_staff from public.app_users au where au.user_id=v_actor and au.active=true;
 if coalesce(trim(v_staff),'')='' then raise exception 'Staff profile is required';end if;
 perform pg_advisory_xact_lock(hashtext('BB_COMBINED_CASH:'||v_request_text));
 select * into v_existing from public.bb_salesman_combined_cash_submissions where request_id=v_request_id;
 if found then
   if v_existing.actor_user_id<>v_actor or v_existing.payload_fingerprint<>v_fingerprint
   then raise exception 'This combined cash request ID was already used for different details';end if;
   return v_existing.result || jsonb_build_object('duplicate',true);
 end if;
 if v_sale_count>0 then
   select min(coalesce(i.location_code,'')) into v_location
   from public.invoices i
   where i.invoice_id in (select jsonb_array_elements_text(v_sale_ids));
   if v_location is null or v_location='' then raise exception 'Sale location missing';end if;
 end if;
 if v_ar_count>0 and coalesce(v_sales->>'closeMethod','Hand Cash to Accountant')<>'Hand Cash to Accountant' then
   raise exception 'Combined A/R cash handover must be handed to Accountant; use the separate deposit workflow for bank deposits';
 end if;
 for v_ar_entry in select value from jsonb_array_elements(v_ar) loop
   if jsonb_typeof(v_ar_entry)<>'object' then raise exception 'Invalid receivable cash item';end if;
   v_invoice_id:=trim(coalesce(v_ar_entry->>'invoiceId',''));
   if v_invoice_id='' or v_invoice_id=any(v_invoice_ids) then raise exception 'Missing or repeated receivable invoice';end if;
   v_invoice_ids:=array_append(v_invoice_ids,v_invoice_id);
   select * into v_inv from public.invoices where invoice_id=v_invoice_id for update;
   if not found or v_inv.outstanding<=0 or
     lower(trim(coalesce(v_inv.payment_method,''))) not in ('credit','partially paid in cash','partially paid in bank')
   then raise exception 'Receivable % is not outstanding',v_invoice_id;end if;
   select nullif(trim(c.location_code),'') into v_expected_location
   from public.customers c where c.customer_id=v_inv.customer_id;
   if v_expected_location is null then
     raise exception 'Customer location is missing for invoice %; update the Customer directory first',v_inv.invoice_no;
   end if;
   if not (public.bb_has_module_access('route.ar-all','create') or private.bb_ar_has_assigned_location(v_expected_location))
   then raise exception 'Receivable responsibility access denied for %',v_inv.invoice_no;end if;
   if exists(select 1 from public.ar_request_allocations a
      join public.ar_payment_requests r on r.request_id=a.request_id
      where a.invoice_id=v_invoice_id and lower(coalesce(r.status,''))='processing')
   then raise exception 'Receivable invoice % already has a pending request',v_inv.invoice_no;end if;
   -- Keep sale location independent of the A/R customer collection route.
   if v_location is null then v_location:=v_expected_location;end if;
   if not (v_expected_location=any(v_ar_locations)) then
     v_ar_locations:=array_append(v_ar_locations,v_expected_location);
   end if;
   if nullif(trim(coalesce(v_ar_entry->>'amount','')),'') is null
   then raise exception 'Collected receivable amount required for invoice %',v_inv.invoice_no;end if;
   v_amount:=(v_ar_entry->>'amount')::numeric;
   if v_amount<=0 or v_amount>v_inv.outstanding+0.000001 or v_amount<>round(v_amount,4)
   then raise exception 'Invalid collected receivable amount for invoice %',v_inv.invoice_no;end if;
   if upper(coalesce(v_inv.currency,'')) not in ('USD','KHR') then raise exception 'Invalid receivable currency';end if;
   if upper(v_inv.currency)='USD' then v_total_usd:=v_total_usd+v_amount;
   else v_total_khr:=v_total_khr+v_amount;end if;
   if abs(v_amount-v_inv.outstanding)<=0.000001 then
     if upper(v_inv.currency)='USD' then v_full_usd:=array_append(v_full_usd,v_invoice_id);
     else v_full_khr:=array_append(v_full_khr,v_invoice_id);end if;
   else
     v_partial:=v_partial||jsonb_build_array(jsonb_build_object(
       'invoiceId',v_invoice_id,'amount',v_amount,'currency',upper(v_inv.currency)));
   end if;
 end loop;
 v_note:='Daily Cash Collection combined CASH handover '||v_request_text||'. Cash receivables remain subject to A/R Admin review.';
 if v_sale_count>0 and v_ar_count>0 and coalesce(v_sales->>'allowShortage','false')='true' and not(v_sales ? 'physicalUSD' and v_sales ? 'physicalKHR') then raise exception 'Count all physical cash before submitting a combined shortage';end if;
 if v_sale_count>0 and v_ar_count>0 and v_sales ? 'physicalUSD' then
   v_usd:=(v_sales->>'physicalUSD')::numeric;
   v_khr:=(v_sales->>'physicalKHR')::numeric;
   v_rate:=coalesce((v_sales->>'closingRate')::numeric,0);
   if v_usd is null or v_khr is null or v_usd<0 or v_khr<0 or v_usd::text in ('NaN','Infinity') or v_khr::text in ('NaN','Infinity')
    or v_rate::text in ('NaN','Infinity') or v_rate<0 or (v_khr+v_total_khr>0 and v_rate=0)
    or round(v_usd,2)<>v_usd or round(v_khr)<>v_khr then raise exception 'Check physical cash and closing rate'; end if;
   v_ausd:=least(v_usd,v_total_usd); v_akhr:=least(v_khr,v_total_khr);
   if v_usd<v_total_usd then v_akhr:=v_akhr+round((v_total_usd-v_usd)*v_rate);end if;
   if v_khr<v_total_khr then v_ausd:=v_ausd+round((v_total_khr-v_khr)/v_rate,2);end if;
   if v_ausd>v_usd or v_akhr>v_khr then raise exception 'Insufficient physical cash for receivables';end if;
   v_sales:=v_sales||jsonb_build_object('actualCashUSD',v_usd-v_ausd,'actualCashKHR',v_khr-v_akhr);
   v_counted:=jsonb_build_object('physicalUSD',v_usd,'physicalKHR',v_khr,'arPhysicalUSD',v_ausd,'arPhysicalKHR',v_akhr);
   v_note:=v_note||format(' Physical total USD %s KHR %s. A/R share USD %s KHR %s. Rate %s.',v_usd,v_khr,v_ausd,v_akhr,v_rate);
 end if;
 if v_sale_count>0 then
   if v_mode='mobile' then
     v_sale_result:=public.bb_dcc_mobile_create_request(
       v_sales||jsonb_build_object('note',left(trim(concat_ws(' | ',nullif(v_sales->>'note',''),v_note)),1000))
     );
   else
     v_sale_result:=public.bb_dcc_create_request(
       v_sales||jsonb_build_object('note',left(trim(concat_ws(' | ',nullif(v_sales->>'note',''),v_note)),1000))
     );
   end if;
 end if;
 for v_partial_item in select value from jsonb_array_elements(v_ar) loop
   v_ar_result:=private.bb_dcc_pending_ar_v1(jsonb_build_object(
       'invoiceId',v_partial_item->>'invoiceId','amount',(v_partial_item->>'amount')::numeric,
       'paymentDate',v_report_date,'requestType','Direct Request','note',v_note));
   v_ar_results:=v_ar_results||jsonb_build_array(v_ar_result);
 end loop;
 v_result:=v_counted||jsonb_build_object('success',true,'requestId',v_request_text,
   'locationCode',v_location,'sourceMode',v_mode,'arCustomerLocationCodes',to_jsonb(v_ar_locations),'sales',v_sale_result,'receivables',v_ar_results,
   'salesInvoiceCount',v_sale_count,'arInvoiceCount',v_ar_count,
   'arAmountUSD',v_total_usd,'arAmountKHR',v_total_khr,
   'salesStatus',case when v_sale_count>0 then 'Pending' else 'Not requested' end,
   'receivableStatus',case when v_ar_count>0 then 'Processing' else 'Not requested' end,
   'message','Combined handover split into existing Daily Cash and A/R pending request workflows. No A/R payment, cash vault, or bank balance was created.');
 insert into public.bb_salesman_combined_cash_submissions(request_id,actor_user_id,actor_staff_id,payload_fingerprint,result)
 values(v_request_id,v_actor,v_staff,v_fingerprint,v_result);
 return v_result;
end;
$function$
;
