-- ============================================================================
-- اختبار عزل طلبات التقييم (البند 1.5) — يُشغَّل في Supabase SQL Editor
-- ============================================================================
-- شغّله بعد تشغيل 20260730_profiles_and_rls.sql. يختار مستخدمين حقيقيين
-- موجودين (أخصائي عنده طلبات، موظف مقيّم، موظف بدون مهام)، ويتقمّص كل واحد
-- منهم داخل قاعدة البيانات بنفس الطريقة اللي يستخدمها Supabase مع جلسة
-- المستخدم، ويشوف وش يقدر يقرا أو يعدّل.
--
-- ما يغيّر أي بيانات: كل محاولة كتابة تنلغى قبل ما تنحفظ، حتى لو نجحت.
-- آمن لإعادة التشغيل. النتيجة جدول واحد، وكل سطر لازم يطلع ✅.
-- ⏭️ يعني ما لقى مستخدم مناسب لهذا الاختبار، مو خطأ.
-- ============================================================================

create temp table if not exists _rls_test (n int, step text, result text);
truncate _rls_test;

do $$
declare
  v_spec uuid;          -- أخصائي عنده طلب واحد على الأقل
  v_spec_email text;
  v_own uuid;           -- طلب من طلبات هذا الأخصائي
  v_other uuid;         -- طلب مو له وما هو مقيّم فيه
  v_emp uuid;           -- موظف مسجّل كمقيّم في طلب
  v_emp_email text;
  v_emp_eval uuid;
  v_idle uuid;          -- موظف ما هو مقيّم في أي طلب
  v_tmp uuid;
  v_a int;
  v_b int;
  v_c int;
  v_expected int;
  v_ids uuid[];
  v_extra text;
begin
  -- 1) ما بقى غير سياسات الملف ------------------------------------------------
  select string_agg(format('%s: "%s"', tablename, policyname), '، ' order by tablename, policyname)
  into v_extra
  from pg_policies
  where schemaname = 'public'
    and tablename in ('evaluations', 'vendors', 'evaluators', 'evf_criteria', 'evaluated_items')
    and policyname not in (
      'role scoped read', 'owner can insert', 'owner can update', 'admin can delete',
      'read with the evaluation', 'evaluation owner can insert',
      'evaluation owner can update', 'evaluation owner can delete'
    );
  insert into _rls_test values (1, 'ما فيه سياسات غير سياسات الملف',
    case when v_extra is null then '✅'
         else '❌ سياسات زيادة (أو الملف ما انشغّل): ' || v_extra end);

  -- بدون هذي الصلاحية كل اختبار تحت بيفشل بـ "permission denied to set role"،
  -- وبعضها ينتظر "ممنوع" أصلاً فبيطلع ✅ غلط، فنوقف هنا.
  if not (pg_has_role('anon', 'member') and pg_has_role('authenticated', 'member')) then
    insert into _rls_test values (2, 'تقمّص المستخدمين',
      '⚠️ دور المحرر (' || current_user || ') ما يقدر يتقمّص anon و authenticated، فالاختبارات ما تنفع');
    return;
  end if;

  -- اختيار المستخدمين (بصلاحية المحرر اللي تشوف كل شي) -------------------------
  select p.id, p.email into v_spec, v_spec_email
  from public.profiles p
  where p.role = 'specialist'
    and exists (select 1 from public.evaluations ev where ev.created_by = p.id)
  limit 1;

  if v_spec is not null then
    select id into v_own from public.evaluations
    where created_by = v_spec order by created_at desc limit 1;

    select ev.id into v_other from public.evaluations ev
    where ev.created_by is distinct from v_spec
      and not exists (
        select 1 from public.evaluators e
        where e.evaluation_id = ev.id and lower(btrim(e.email)) = lower(btrim(v_spec_email))
      )
    order by ev.created_at desc limit 1;
  end if;

  select p.id, p.email into v_emp, v_emp_email
  from public.profiles p
  where p.role = 'employee'
    and exists (select 1 from public.evaluators e where lower(btrim(e.email)) = lower(btrim(p.email)))
  limit 1;

  if v_emp is not null then
    select e.evaluation_id into v_emp_eval from public.evaluators e
    where lower(btrim(e.email)) = lower(btrim(v_emp_email)) limit 1;
  end if;

  select p.id into v_idle
  from public.profiles p
  where p.role = 'employee'
    and not exists (select 1 from public.evaluators e where lower(btrim(e.email)) = lower(btrim(p.email)))
  limit 1;

  -- 2) زائر بدون تسجيل دخول ---------------------------------------------------
  v_a := null; v_b := null; v_c := null;
  begin
    perform set_config('request.jwt.claims', '{"role":"anon"}', true);
    perform set_config('request.jwt.claim.sub', '', true);
    set local role anon;
    select count(*) into v_a from public.evaluations;
    select count(*) into v_b from public.vendors;
    select count(*) into v_c from public.evaluators;
    reset role;
    insert into _rls_test values (2, 'زائر بدون تسجيل دخول ما يشوف أي طلب',
      case when v_a + v_b + v_c = 0 then '✅ ما يشوف شي'
           else format('❌ يشوف %s طلب و %s مورد و %s مقيّم', v_a, v_b, v_c) end);
  exception
    when insufficient_privilege then
      insert into _rls_test values (2, 'زائر بدون تسجيل دخول ما يشوف أي طلب', '✅ ممنوع من الجداول أصلاً');
    when others then
      insert into _rls_test values (2, 'زائر بدون تسجيل دخول ما يشوف أي طلب', '⚠️ ' || sqlerrm);
  end;

  -- 3) موظف ما عنده مهام ------------------------------------------------------
  if v_idle is null then
    insert into _rls_test values (3, 'موظف بدون مهام ما يشوف أي طلب', '⏭️ ما فيه موظف بدون مهام');
  else
    v_a := null; v_b := null; v_c := null;
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', v_idle, 'role', 'authenticated')::text, true);
      perform set_config('request.jwt.claim.sub', v_idle::text, true);
      set local role authenticated;
      select count(*) into v_a from public.evaluations;
      select count(*) into v_b from public.vendors;
      select count(*) into v_c from public.evaluators;
      reset role;
      insert into _rls_test values (3, 'موظف بدون مهام ما يشوف أي طلب',
        case when v_a + v_b + v_c = 0 then '✅ ما يشوف شي'
             else format('❌ يشوف %s طلب و %s مورد و %s مقيّم', v_a, v_b, v_c) end);
    exception when others then
      insert into _rls_test values (3, 'موظف بدون مهام ما يشوف أي طلب', '⚠️ ' || sqlerrm);
    end;
  end if;

  -- 4) موظف مقيّم: يشوف طلباته فقط ---------------------------------------------
  if v_emp is null then
    insert into _rls_test values (4, 'المقيّم يشوف الطلبات اللي هو فيها فقط', '⏭️ ما فيه موظف مسجّل كمقيّم');
  else
    select count(distinct e.evaluation_id) into v_expected
    from public.evaluators e where lower(btrim(e.email)) = lower(btrim(v_emp_email));
    v_a := null; v_b := null;
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', v_emp, 'role', 'authenticated')::text, true);
      perform set_config('request.jwt.claim.sub', v_emp::text, true);
      set local role authenticated;
      select count(*) into v_a from public.evaluations;
      select coalesce(array_agg(distinct evaluation_id), '{}') into v_ids from public.vendors;
      reset role;
      select count(*) into v_b from unnest(v_ids) as x(id)
      where not exists (
        select 1 from public.evaluators e
        where e.evaluation_id = x.id and lower(btrim(e.email)) = lower(btrim(v_emp_email))
      );
      insert into _rls_test values (4, 'المقيّم يشوف الطلبات اللي هو فيها فقط',
        case when v_a = v_expected and v_b = 0 then format('✅ يشوف %s من %s', v_a, v_expected)
             else format('❌ يشوف %s طلب (المتوقع %s)، وموردين من %s طلب ما هو فيه', v_a, v_expected, v_b) end);
    exception when others then
      insert into _rls_test values (4, 'المقيّم يشوف الطلبات اللي هو فيها فقط', '⚠️ ' || sqlerrm);
    end;

    -- 5) المقيّم ما يقدر يعدّل الطلب (مثلاً يعتمده بنفسه) ------------------------
    v_a := null;
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', v_emp, 'role', 'authenticated')::text, true);
      perform set_config('request.jwt.claim.sub', v_emp::text, true);
      set local role authenticated;
      update public.evaluations set status = status where id = v_emp_eval;
      get diagnostics v_a = row_count;
      raise exception using errcode = 'QTRLB';
    exception
      when sqlstate 'QTRLB' then
        insert into _rls_test values (5, 'المقيّم ما يقدر يعدّل الطلب أو يعتمده بنفسه',
          case when v_a = 0 then '✅ ممنوع' else '❌ قدر يعدّل (وانلغى التعديل)' end);
      when others then
        insert into _rls_test values (5, 'المقيّم ما يقدر يعدّل الطلب أو يعتمده بنفسه', '⚠️ ' || sqlerrm);
    end;
  end if;

  -- 6) الأخصائي يشوف طلباته واللي هو مقيّم فيها فقط ------------------------------
  if v_spec is null then
    insert into _rls_test values (6, 'الأخصائي يشوف طلباته واللي هو مقيّم فيها فقط', '⏭️ ما فيه أخصائي عنده طلبات');
  else
    select count(*) into v_expected from public.evaluations ev
    where ev.created_by = v_spec
       or exists (
         select 1 from public.evaluators e
         where e.evaluation_id = ev.id and lower(btrim(e.email)) = lower(btrim(v_spec_email))
       );
    v_a := null; v_b := null;
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', v_spec, 'role', 'authenticated')::text, true);
      perform set_config('request.jwt.claim.sub', v_spec::text, true);
      set local role authenticated;
      select count(*) into v_a from public.evaluations;
      select coalesce(array_agg(distinct evaluation_id), '{}') into v_ids from public.vendors;
      reset role;
      select count(*) into v_b from unnest(v_ids) as x(id)
      where not exists (select 1 from public.evaluations ev where ev.id = x.id and ev.created_by = v_spec)
        and not exists (
          select 1 from public.evaluators e
          where e.evaluation_id = x.id and lower(btrim(e.email)) = lower(btrim(v_spec_email))
        );
      insert into _rls_test values (6, 'الأخصائي يشوف طلباته واللي هو مقيّم فيها فقط',
        case when v_a = v_expected and v_b = 0 then format('✅ يشوف %s من %s', v_a, v_expected)
             else format('❌ يشوف %s طلب (المتوقع %s)، وموردين من %s طلب مو له', v_a, v_expected, v_b) end);
    exception when others then
      insert into _rls_test values (6, 'الأخصائي يشوف طلباته واللي هو مقيّم فيها فقط', '⚠️ ' || sqlerrm);
    end;

    -- 7) الأخصائي ما يقدر يعدّل أو يحذف في طلب غيره ----------------------------
    if v_other is null then
      insert into _rls_test values (7, 'الأخصائي ما يعدّل ولا يحذف في طلب غيره', '⏭️ ما فيه طلب لغيره');
      insert into _rls_test values (8, 'الأخصائي ما يضيف مورد في طلب غيره', '⏭️ ما فيه طلب لغيره');
    else
      v_a := null; v_b := null; v_c := null;
      begin
        perform set_config('request.jwt.claims', json_build_object('sub', v_spec, 'role', 'authenticated')::text, true);
        perform set_config('request.jwt.claim.sub', v_spec::text, true);
        set local role authenticated;
        update public.evaluations set project_name = project_name where id = v_other;
        get diagnostics v_a = row_count;
        update public.vendors set name = name where evaluation_id = v_other;
        get diagnostics v_b = row_count;
        delete from public.evaluators where evaluation_id = v_other;
        get diagnostics v_c = row_count;
        raise exception using errcode = 'QTRLB';
      exception
        when sqlstate 'QTRLB' then
          insert into _rls_test values (7, 'الأخصائي ما يعدّل ولا يحذف في طلب غيره',
            case when v_a + v_b + v_c = 0 then '✅ ممنوع'
                 else format('❌ عدّل %s طلب و %s مورد وحذف %s مقيّم (وانلغى كله)', v_a, v_b, v_c) end);
        when others then
          insert into _rls_test values (7, 'الأخصائي ما يعدّل ولا يحذف في طلب غيره', '⚠️ ' || sqlerrm);
      end;

      -- 8) ولا يضيف مورد في طلب غيره
      begin
        perform set_config('request.jwt.claims', json_build_object('sub', v_spec, 'role', 'authenticated')::text, true);
        perform set_config('request.jwt.claim.sub', v_spec::text, true);
        set local role authenticated;
        insert into public.vendors (evaluation_id, name) values (v_other, 'RLS-SELFTEST');
        raise exception using errcode = 'QTRLB';
      exception
        when insufficient_privilege then
          insert into _rls_test values (8, 'الأخصائي ما يضيف مورد في طلب غيره', '✅ ممنوع');
        when sqlstate 'QTRLB' then
          insert into _rls_test values (8, 'الأخصائي ما يضيف مورد في طلب غيره', '❌ انضاف (وانلغى)');
        when others then
          insert into _rls_test values (8, 'الأخصائي ما يضيف مورد في طلب غيره', '⚠️ ' || sqlerrm);
      end;
    end if;

    -- 9) الأخصائي يقدر يدير طلبه بنفس خطوات الشاشة --------------------------------
    -- إنشاء طلب جديد ثم قراءته (.insert().select())، إضافة مورد ثم قراءته،
    -- تعديل الطلب، وحذف المورد. كله ينلغى في النهاية.
    v_a := null; v_b := null; v_c := null; v_tmp := null;
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', v_spec, 'role', 'authenticated')::text, true);
      perform set_config('request.jwt.claim.sub', v_spec::text, true);
      set local role authenticated;

      insert into public.evaluations (pr_number, project_name, deadline, type, status, created_by)
      select ev.pr_number || '-RLS-SELFTEST', ev.project_name, ev.deadline, ev.type, ev.status, v_spec
      from public.evaluations ev where ev.id = v_own
      returning id into v_tmp;

      insert into public.vendors (evaluation_id, name) values (v_tmp, 'RLS-SELFTEST')
      returning 1 into v_a;

      update public.evaluations set project_name = project_name where id = v_tmp;
      get diagnostics v_b = row_count;

      delete from public.vendors where evaluation_id = v_tmp;
      get diagnostics v_c = row_count;

      raise exception using errcode = 'QTRLB';
    exception
      when sqlstate 'QTRLB' then
        insert into _rls_test values (9, 'الأخصائي ينشئ ويعدّل طلبه ومورديه عادي',
          case when v_tmp is not null and v_a = 1 and v_b = 1 and v_c = 1 then '✅ شغّال (وانلغى)'
               else format('❌ إنشاء: %s، مورد: %s، تعديل: %s، حذف: %s', v_tmp is not null, v_a, v_b, v_c) end);
      when others then
        insert into _rls_test values (9, 'الأخصائي ينشئ ويعدّل طلبه ومورديه عادي', '❌ ' || sqlerrm);
    end;

    -- 10) وما يقدر ينقل طلبه لغيره بتغيير created_by -----------------------------
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', v_spec, 'role', 'authenticated')::text, true);
      perform set_config('request.jwt.claim.sub', v_spec::text, true);
      set local role authenticated;
      update public.evaluations set created_by = null where id = v_own;
      raise exception using errcode = 'QTRLB';
    exception
      when insufficient_privilege then
        insert into _rls_test values (10, 'الأخصائي ما يقدر ينقل ملكية طلبه', '✅ ممنوع');
      when sqlstate 'QTRLB' then
        insert into _rls_test values (10, 'الأخصائي ما يقدر ينقل ملكية طلبه', '❌ قدر (وانلغى)');
      when others then
        insert into _rls_test values (10, 'الأخصائي ما يقدر ينقل ملكية طلبه', '⚠️ ' || sqlerrm);
    end;
  end if;

  -- 11) دالة تسليم التقييم للسيرفر فقط ----------------------------------------
  -- تثق برقم المقيّم اللي يوصلها، فلو قدر أي مستخدم يستدعيها مباشرة بيقدر
  -- يسلّم تقييم باسم غيره.
  v_tmp := coalesce(v_emp, v_idle, v_spec);
  if v_tmp is null then
    insert into _rls_test values (11, 'المستخدم ما يقدر يستدعي دالة تسليم التقييم مباشرة', '⏭️ ما فيه مستخدم');
  else
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', v_tmp, 'role', 'authenticated')::text, true);
      perform set_config('request.jwt.claim.sub', v_tmp::text, true);
      set local role authenticated;
      perform public.submit_evaluator_entry(
        coalesce(v_emp_eval, v_own, '00000000-0000-0000-0000-000000000000'::uuid), 0, '{}'::jsonb
      );
      raise exception using errcode = 'QTRLB';
    exception
      when insufficient_privilege then
        insert into _rls_test values (11, 'المستخدم ما يقدر يستدعي دالة تسليم التقييم مباشرة', '✅ ممنوع');
      when sqlstate 'QTRLB' or no_data_found then
        insert into _rls_test values (11, 'المستخدم ما يقدر يستدعي دالة تسليم التقييم مباشرة', '❌ قدر يستدعيها (وانلغى)');
      when undefined_function then
        insert into _rls_test values (11, 'المستخدم ما يقدر يستدعي دالة تسليم التقييم مباشرة', '❌ الدالة مو موجودة: الملف ما انشغّل');
      when others then
        insert into _rls_test values (11, 'المستخدم ما يقدر يستدعي دالة تسليم التقييم مباشرة', '⚠️ ' || sqlerrm);
    end;
  end if;

  reset role;
end $$;

select n as "#", step as "الاختبار", result as "النتيجة"
from _rls_test
order by n;
