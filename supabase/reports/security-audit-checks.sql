-- ============================================================================
-- فحص البيانات الحالية بحثاً عن آثار تلاعب — نظام قيّم
-- ============================================================================
-- الاستخدام: الصق الملف كاملًا في Supabase SQL Editor واضغط Run.
-- النتيجة جدول واحد: كل صف = ملاحظة تستاهل مراجعة يدوية.
-- جدول فاضي = ما فيه أي مؤشر من المؤشرات أدناه.
--
-- الفحص للقراءة فقط: لا ينشئ ولا يعدّل ولا يحذف أي شيء، فتشغيله آمن
-- في أي وقت وبأي عدد من المرات.
--
-- المرجع: docs/security-remediation-plan.md (المرحلة P0).
--
-- المؤشرات:
--   1. حساب من خارج نطاق @mngdp.com (أو بدون إيميل)
--   2. مدير الإدارة في الطلب هو صاحب الطلب نفسه
--   3. صاحب الطلب المكتوب يختلف عن الحساب اللي أنشأ الطلب
--   4. مبلغ أقل من 1,000 ريال (غالباً انحفظ غلط بسبب الفاصلة)
--   5. طلب تجاوز مدير الإدارة: حالته بعد مرحلته بدون موافقة مسجّلة
--   6. طلب تجاوز الأخصائي: حالته بعد المراجعة بدون مراجعة مسجّلة
--   7. طلب فوق 50,000 وصل للاعتماد التنفيذي أو بعده بدون اكتمال اللجنة
--   8. اللجنة مسجّلة "مكتملة" وفيه عضو ما أقر
--   9. بانتظار الإقفال أو مقفل بدون اعتماد تنفيذي مسجّل
--  10. المعتمد التنفيذي المسجّل في الطلب مو موجود في قائمة المعتمدين
--  11. تاريخ اعتماد في المستقبل (التواريخ تجي من جهاز المستخدم)
-- ============================================================================

with r as (
  select
    d.*,
    lower(trim(d.requester_email)) as requester_l,
    lower(trim(d.dept_manager_email)) as manager_l,
    lower(trim(u.email)) as creator_l
  from public.direct_purchase_requests d
  left join auth.users u on u.id = d.created_by
),
findings as (
  -- 1 ---------------------------------------------------------------------
  select
    '1. حساب من خارج النطاق' as check_name,
    coalesce(u.email, '(بدون إيميل)') as ref,
    'الدور: ' || coalesce(p.role, '(بدون profile)')
      || ' — المزود: ' || coalesce(u.raw_app_meta_data ->> 'provider', '?')
      || ' — آخر دخول: ' || coalesce(to_char(u.last_sign_in_at, 'YYYY-MM-DD HH24:MI'), 'أبداً') as details,
    u.created_at as at
  from auth.users u
  left join public.profiles p on p.id = u.id
  where u.email is null or u.email !~* '^[^@\s]+@mngdp\.com$'

  union all
  -- 2 ---------------------------------------------------------------------
  select
    '2. مدير الإدارة هو صاحب الطلب',
    request_number,
    'المدير: ' || dept_manager_email || ' — الحالة: ' || status,
    created_at
  from r
  where manager_l = requester_l or manager_l = creator_l

  union all
  -- 3 ---------------------------------------------------------------------
  select
    '3. صاحب الطلب لا يطابق الحساب المنشئ',
    request_number,
    'المكتوب: ' || requester_email || ' — المنشئ: ' || coalesce(creator_l, '(محذوف أو فاضي)'),
    created_at
  from r
  where creator_l is null or creator_l <> requester_l

  union all
  -- 4 ---------------------------------------------------------------------
  select
    '4. مبلغ أقل من 1,000 ريال',
    request_number,
    'المبلغ: ' || estimated_cost::text || ' — الحالة: ' || status,
    created_at
  from r
  where estimated_cost < 1000

  union all
  -- 5 ---------------------------------------------------------------------
  select
    '5. تجاوز موافقة مدير الإدارة',
    request_number,
    'الحالة: ' || status
      || ' — موافقة المدير: ' || coalesce(dept_manager_approval_status, '(فاضي)')
      || ' — تاريخها: ' || coalesce(dept_manager_approval_date::text, '(فاضي)'),
    created_at
  from r
  where status in (
      'pending_procurement_assign', 'pending_specialist_review',
      'pending_committee_secretary', 'pending_committee_approval',
      'pending_executive_approval', 'pending_admin_approval',
      'pending_closure', 'approved', 'closed_by_specialist'
    )
    and (dept_manager_approval_status is distinct from 'approved' or dept_manager_approval_date is null)

  union all
  -- 6 ---------------------------------------------------------------------
  select
    '6. تجاوز مراجعة الأخصائي',
    request_number,
    'الحالة: ' || status
      || ' — الأخصائي: ' || coalesce(assigned_specialist_email, '(فاضي)')
      || ' — تاريخ المراجعة: ' || coalesce(specialist_review_date::text, '(فاضي)'),
    created_at
  from r
  where status in (
      'pending_committee_secretary', 'pending_committee_approval',
      'pending_executive_approval', 'pending_admin_approval',
      'pending_closure', 'approved'
    )
    and (assigned_specialist_email is null or specialist_review_date is null)

  union all
  -- 7 ---------------------------------------------------------------------
  select
    '7. فوق 50,000 بدون لجنة',
    request_number,
    'المبلغ: ' || estimated_cost::text || ' — الحالة: ' || status,
    created_at
  from r
  where estimated_cost > 50000
    and status in ('pending_executive_approval', 'pending_admin_approval', 'pending_closure', 'approved')
    and committee_completed_at is null

  union all
  -- 8 ---------------------------------------------------------------------
  select
    '8. لجنة مكتملة بإقرار ناقص',
    request_number,
    'أعضاء بدون إقرار: ' || coalesce((
      select string_agg(coalesce(a ->> 'email', '?'), '، ')
      from jsonb_array_elements(coalesce(committee_attendees, '[]'::jsonb)) a
      where coalesce((a ->> 'has_approved')::boolean, false) = false
    ), '(قائمة الحضور فاضية)'),
    created_at
  from r
  where committee_completed_at is not null
    and (
      jsonb_array_length(coalesce(committee_attendees, '[]'::jsonb)) = 0
      or exists (
        select 1
        from jsonb_array_elements(committee_attendees) a
        where coalesce((a ->> 'has_approved')::boolean, false) = false
      )
    )

  union all
  -- 9 ---------------------------------------------------------------------
  -- الطلبات المعتمدة قبل مرحلة المعتمد التنفيذي اعتمدها مدير المشتريات
  -- (admin_approval_date)، فما تنحسب هنا.
  select
    '9. إقفال بدون اعتماد تنفيذي',
    request_number,
    'الحالة: ' || status
      || ' — قرار التنفيذي: ' || coalesce(executive_decision, '(فاضي)'),
    created_at
  from r
  where status in ('pending_closure', 'approved')
    and (executive_decision is distinct from 'approved' or executive_approval_date is null)
    and admin_approval_date is null

  union all
  -- 10 --------------------------------------------------------------------
  select
    '10. معتمد تنفيذي غير موجود في القائمة',
    request_number,
    'المعتمد المسجّل: ' || executive_approver_email || ' — الحالة: ' || status,
    created_at
  from r
  where executive_approver_email is not null
    and not exists (
      select 1 from public.direct_purchase_executives x
      where lower(trim(x.email)) = lower(trim(r.executive_approver_email))
    )

  union all
  -- 11 --------------------------------------------------------------------
  select
    '11. تاريخ في المستقبل',
    request_number,
    'مدير الإدارة: ' || coalesce(dept_manager_approval_date::text, '-')
      || ' — الأخصائي: ' || coalesce(specialist_review_date::text, '-')
      || ' — التنفيذي: ' || coalesce(executive_approval_date::text, '-')
      || ' — الإقفال: ' || coalesce(closure_date::text, '-'),
    created_at
  from r
  where greatest(
      dept_manager_approval_date, specialist_review_date, committee_submitted_at,
      committee_completed_at, executive_approval_date, closure_date
    ) > now() + interval '10 minutes'
)
select check_name as "المؤشر", ref as "المرجع", details as "التفاصيل", at as "التاريخ"
from findings
order by split_part(check_name, '.', 1)::int, at desc;
