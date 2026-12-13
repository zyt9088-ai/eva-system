-- ============================================================================
-- فحص إيميلات المقيّمين (#12) — للقراءة فقط، يُشغَّل في Supabase SQL Editor
-- ============================================================================
-- يطلّع طلبات التقييم اللي فيها مقيّم ما راح يقدر يسلّم تقييمه، فالطلب يعلق
-- وما يوصل "EVALUATED":
--   1. مقيّم بدون إيميل: ما يوصله إشعار، وما تظهر له المهمة.
--   2. نفس المقيّم مرتين في الطلب: الخانة الثانية ما تنعبى أبداً.
--   3. إيميل من خارج @mngdp.com: صاحبه ما يقدر يسجّل دخول أصلاً.
--
-- الحروف الكبيرة والمسافات ما تطلع هنا: المقارنة صارت تتجاهلها، فما تأثر.
-- الصفوف الحالية ما تتعدّل بسكربت عمداً: التقييمات المرسلة مربوطة بترتيب
-- المقيّم في القائمة (#20)، وتعديل الصف ممكن يغيّر الترتيب. الحل لأي طلب يطلع
-- هنا: صاحبه يفتحه ويعدّله من الشاشة (التعديل يعيد فتح الطلب للمقيّمين).
-- الطلبات المعتمدة (APPROVED) مستبعدة لأنها خلصت.
-- ============================================================================

with ev as (
  select
    e.evaluation_id,
    e.name,
    e.email,
    lower(btrim(coalesce(e.email, ''))) as norm
  from public.evaluators e
  join public.evaluations r on r.id = e.evaluation_id
  where r.status is distinct from 'APPROVED'
),
issues as (
  select evaluation_id, '1. بدون إيميل' as issue, coalesce(name, '—') as detail
  from ev where norm = ''

  union all
  select evaluation_id, '2. مقيّم مكرر', norm || ' (' || count(*) || ' مرات)'
  from ev where norm <> ''
  group by evaluation_id, norm
  having count(*) > 1

  union all
  select evaluation_id, '3. من خارج النطاق', email
  from ev where norm <> '' and norm !~ '^[^@\s]+@mngdp\.com$'
)
select
  i.issue as "المشكلة",
  r.pr_number as "رقم الطلب",
  r.project_name as "المشروع",
  r.status as "الحالة",
  i.detail as "التفاصيل",
  coalesce(p.email, '—') as "صاحب الطلب"
from issues i
join public.evaluations r on r.id = i.evaluation_id
left join public.profiles p on p.id = r.created_by
order by i.issue, r.created_at desc;
