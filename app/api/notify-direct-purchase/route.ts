import { NextRequest, NextResponse } from "next/server";
import { resend, RESEND_FROM_EMAIL } from "@/lib/resend";
import { supabaseAdmin } from "@/lib/supabase/admin";
import { createClient } from "@/lib/supabase/server";
import { isSecretaryRole } from "@/lib/direct-purchase-types";
import { escapeHtml } from "@/lib/html";

type RequestRow = Record<string, unknown>;

// Every notification announces something that has already happened to the
// request, so it only goes out while the request is really in the state the
// message describes. Otherwise anyone able to open a request could make the
// system mail a genuine-looking "approved" notice for one never approved.
const ACTION_PRECONDITIONS: Record<string, (r: RequestRow) => boolean> = {
  created: (r) => r.status === "pending_dept_manager",
  pending_dept_manager: (r) => r.status === "pending_dept_manager",
  dept_manager_approved: (r) =>
    r.status === "pending_procurement_assign" && r.dept_manager_approval_status === "approved",
  dept_manager_returned: (r) =>
    r.status === "returned_to_requester" && r.dept_manager_approval_status === "returned",
  dept_manager_rejected: (r) => r.status === "dept_manager_rejected",
  referred_to_committee: (r) => r.status === "pending_committee_secretary",
  minutes_submitted: (r) => r.status === "pending_committee_approval",
  committee_completed: (r) =>
    Boolean(r.committee_completed_at) &&
    (r.status === "pending_executive_approval" || r.status === "rejected"),
  executive_approval_requested: (r) => r.status === "pending_executive_approval",
  executive_approved: (r) => r.status === "pending_closure" && r.executive_decision === "approved",
  executive_rejected: (r) => r.status === "rejected" && r.executive_decision === "rejected",
  request_closed: (r) => r.status === "approved",
  returned_by_admin: (r) => r.status === "returned_to_requester" && Boolean(r.admin_notes),
  admin_approved: (r) => r.status === "approved",
  // The reminder resolves its recipient from whatever the status is now.
  reminder: () => true,
};

export async function POST(request: NextRequest) {
  try {
    // The caller has to be signed in, and the request is read through their
    // own session so RLS decides whether they may touch it at all. The
    // service-role client is kept only for looking up recipients (committee,
    // admins, executives) the caller can't necessarily read themselves.
    const supabase = await createClient();
    const {
      data: { user },
    } = await supabase.auth.getUser();

    if (!user) {
      const message = "انتهت الجلسة — سجّل الدخول من جديد ثم أعد المحاولة";
      return NextResponse.json({ success: false, error: message, message }, { status: 401 });
    }

    const { requestId, action = "created" } = await request.json();
    if (!requestId) {
      return NextResponse.json({ error: "Missing requestId" }, { status: 400 });
    }

    // Own keys only, so "constructor" and friends don't pass as an action.
    const precondition = Object.hasOwn(ACTION_PRECONDITIONS, action)
      ? ACTION_PRECONDITIONS[action]
      : undefined;
    if (!precondition) {
      return NextResponse.json({ error: "Unknown notification action" }, { status: 400 });
    }

    const { data: reqData, error } = await supabase
      .from("direct_purchase_requests")
      .select("*")
      .eq("id", requestId)
      .maybeSingle();

    if (error || !reqData) {
      return NextResponse.json({ error: "Direct purchase request not found" }, { status: 404 });
    }

    if (!precondition(reqData)) {
      const message = "لم يُرسل الإشعار لأن حالة الطلب الحالية لا تطابق نوعه";
      return NextResponse.json({ success: false, error: message, message }, { status: 409 });
    }

    if (!resend) {
      console.warn("Resend API key is not configured. Skipping email notification.");
      return NextResponse.json({
        success: false,
        message: "خدمة البريد غير مهيأة على الخادم (RESEND_API_KEY مفقود)",
      });
    }

    // Always build the link from the public site URL when it's configured —
    // otherwise a notification triggered while testing locally reaches the
    // approver with a `localhost` link they can't open.
    const origin = (process.env.NEXT_PUBLIC_SITE_URL || request.nextUrl.origin).replace(/\/+$/, "");
    // Committee recipients are being asked to work on the minutes themselves,
    // so send them straight to the minutes sheet rather than the overview.
    const goesToMinutes =
      action === "referred_to_committee" ||
      action === "minutes_submitted" ||
      (action === "reminder" &&
        (reqData.status === "pending_committee_secretary" || reqData.status === "pending_committee_approval"));

    const requestLink = goesToMinutes
      ? `${origin}/direct-purchase/${reqData.id}/minutes`
      : `${origin}/direct-purchase/${reqData.id}`;

    let targetEmail = "";
    let targetName = "";
    let subject = "";
    let headerTitle = "طلب اعتماد مبرر شراء مباشر";
    let bodyText = "";
    // Only the reminder path fans out to more than one recipient (a committee,
    // or every admin when the stage isn't owned by a named person).
    let extraRecipients: string[] = [];

    // The minutes are the secretary's job, and the request's own attendee list
    // is empty until the minutes are drafted — so the secretary and their
    // deputy are always resolved from the master committee list.
    const fetchSecretaries = async () => {
      const { data: members } = await supabaseAdmin
        .from("direct_purchase_committee")
        .select("name, email, role");
      return (members || []).filter((m: { role?: string }) => isSecretaryRole(m.role));
    };

    const fetchAdminEmails = async () => {
      const { data } = await supabaseAdmin.from("profiles").select("email").eq("role", "admin");
      return (data || []).map((p: { email: string }) => p.email).filter(Boolean);
    };

    // The final signature sits with whichever roster row is flagged as the
    // standing approver — that's how a deputy stands in while the director is
    // away. The director is the fallback when nobody has set the flag yet.
    const fetchActiveExecutive = async () => {
      const { data } = await supabaseAdmin
        .from("direct_purchase_executives")
        .select("name, email, role, is_active_approver")
        .order("created_at", { ascending: true });
      const rows = data || [];
      return (
        rows.find((x: { is_active_approver?: boolean }) => x.is_active_approver) ||
        rows.find((x: { role?: string }) => x.role === "executive") ||
        null
      );
    };

    if (action === "referred_to_committee") {
      const secretaries = await fetchSecretaries();

      if (secretaries.length === 0) {
        return NextResponse.json({
          success: false,
          message: "لا يوجد أمين لجنة معيّن — أضِف أمين اللجنة من صفحة لجنة الشراء المباشر",
        });
      }

      targetEmail = secretaries[0].email;
      targetName = secretaries[0].name || "أمين اللجنة";
      extraRecipients = secretaries.slice(1).map((m: { email: string }) => m.email);

      subject = `إحالة طلب شراء مباشر إلى اللجنة: ${reqData.request_title}`;
      headerTitle = "إحالة طلب إلى لجنة الشراء المباشر";
      bodyText = `تمت إحالة طلب الشراء المباشر رقم <strong>${escapeHtml(reqData.request_number)}</strong> إلى لجنة الشراء المباشر بعد إتمام مراجعة أخصائي المشتريات <strong>${escapeHtml(reqData.assigned_specialist_name) || ""}</strong>، ويتطلب منكم بصفتكم أمين اللجنة تحديد أعضاء الاجتماع وإعداد محضر اللجنة وتوصيتها.${
        reqData.specialist_notes
          ? `<br/><br/><div style="padding: 12px 16px; background: #f8fafc; border-right: 4px solid #0D4435; border-radius: 8px; font-weight: 700; color: #334155;">ملاحظات الأخصائي: ${escapeHtml(reqData.specialist_notes)}</div>`
          : ""
      }`;
    }

    if (action === "minutes_submitted") {
      // Everyone the secretary recorded as present has to acknowledge the
      // minutes electronically, so they all get the same message.
      const attendees = (reqData.committee_attendees || [])
        .map((a: { email?: string }) => a?.email)
        .filter(Boolean);

      if (attendees.length === 0) {
        return NextResponse.json({
          success: false,
          message: "لا يوجد أعضاء حضور مسجّلون في المحضر",
        });
      }

      targetEmail = attendees[0];
      targetName = "أعضاء لجنة الشراء المباشر";
      extraRecipients = attendees.slice(1);

      subject = `محضر لجنة الشراء المباشر بانتظار إقراركم: ${reqData.request_title}`;
      headerTitle = "محضر لجنة الشراء المباشر — بانتظار الإقرار";
      bodyText = `قام أمين اللجنة باعتماد محضر اجتماع لجنة الشراء المباشر بشأن الطلب رقم <strong>${escapeHtml(reqData.request_number)}</strong>، ويتطلب اطلاعكم على المحضر وتوثيق إقراركم الإلكتروني عليه.<br/><br/><div style="padding: 12px 16px; background: ${
        reqData.committee_recommendation === "approved" ? "#ecfdf5" : "#fef2f2"
      }; border-right: 4px solid ${
        reqData.committee_recommendation === "approved" ? "#059669" : "#ef4444"
      }; border-radius: 8px; font-weight: 700; color: #1e293b;">توصية اللجنة: ${
        reqData.committee_recommendation === "approved" ? "الموافقة على الشراء المباشر" : "عدم الموافقة"
      }${reqData.committee_recommendation_reasons ? `<br/>المسوغات: ${escapeHtml(reqData.committee_recommendation_reasons)}` : ""}</div>`;
    }

    if (action === "committee_completed") {
      // The specialist owns the file, so the committee's verdict goes back to
      // them once every member has signed off.
      targetEmail = reqData.assigned_specialist_email;
      targetName = reqData.assigned_specialist_name || "أخصائي المشتريات";

      if (!targetEmail) {
        return NextResponse.json({
          success: false,
          message: "لا يوجد أخصائي مشتريات مكلّف بهذا الطلب لإبلاغه بقرار اللجنة",
        });
      }

      const approved = reqData.committee_recommendation === "approved";
      subject = `قرار لجنة الشراء المباشر بشأن الطلب: ${reqData.request_title}`;
      headerTitle = "اكتمال قرار لجنة الشراء المباشر";
      bodyText = `اكتملت إقرارات جميع أعضاء لجنة الشراء المباشر على محضر الاجتماع بشأن الطلب رقم <strong>${escapeHtml(reqData.request_number)}</strong>.<br/><br/><div style="padding: 12px 16px; background: ${
        approved ? "#ecfdf5" : "#fef2f2"
      }; border-right: 4px solid ${approved ? "#059669" : "#ef4444"}; border-radius: 8px; font-weight: 700; color: #1e293b;">قرار اللجنة: ${
        approved ? "الموافقة على الشراء المباشر" : "عدم الموافقة على الشراء المباشر"
      }${reqData.committee_recommendation_reasons ? `<br/>المسوغات: ${escapeHtml(reqData.committee_recommendation_reasons)}` : ""}</div><br/>يرجى استكمال الإجراءات النظامية بناءً على قرار اللجنة.`;
    }

    // ---- Executive director stage -------------------------------------------
    if (action === "executive_approval_requested") {
      const executive = await fetchActiveExecutive();

      if (!executive) {
        return NextResponse.json({
          success: false,
          message:
            "لم يُحدَّد معتمد تنفيذي بعد — يرجى إضافته من شاشة المعتمدين التنفيذيين قبل إرسال الطلب للاعتماد",
        });
      }

      targetEmail = executive.email;
      targetName = executive.name;
      subject = `طلب شراء مباشر بانتظار اعتمادكم: ${reqData.request_title}`;
      headerTitle = "طلب بانتظار توقيعكم واعتمادكم";

      const routeNote = reqData.committee_completed_at
        ? "وقد دُرس الطلب من لجنة الشراء المباشر واكتملت إقرارات أعضائها على محضر الاجتماع."
        : "ولم يُحَل الطلب للجنة لأن تكلفته دون حد الخمسين ألف ريال، وقد اكتمل تدقيق أخصائي المشتريات له.";

      bodyText = `طلب الشراء المباشر رقم <strong>${escapeHtml(reqData.request_number)}</strong> بانتظار اطلاعكم وتوقيعكم بصفتكم المعتمد التنفيذي، ${routeNote}<br/><br/><div style="padding: 12px 16px; background: #F8FAFC; border-right: 4px solid #C5A059; border-radius: 8px; font-weight: 700; color: #1e293b;">المورد المقترح: ${escapeHtml(reqData.vendor_name) || "—"}<br/>التكلفة التقديرية: ${Number(reqData.estimated_cost || 0).toLocaleString()} ريال</div><br/>يمكنكم فتح ملف الطلب كاملاً بمرفقاته وإجراءاته من الرابط أدناه ثم توقيع الاعتماد.`;
    }

    if (action === "executive_approved") {
      // Approval doesn't end the request — مدير المشتريات closes it, so the
      // hand-off goes to them, with the assigned specialist kept in the loop.
      const adminEmails = await fetchAdminEmails();
      targetEmail = adminEmails[0] || reqData.assigned_specialist_email || "";
      targetName = "مدير المشتريات والعقود";
      extraRecipients = [
        ...adminEmails.slice(1),
        ...(reqData.assigned_specialist_email ? [reqData.assigned_specialist_email] : []),
      ].filter((e: string) => e && e !== targetEmail);

      subject = `اعتماد المدير العام التنفيذي للطلب: ${reqData.request_title}`;
      headerTitle = "اعتماد المدير العام التنفيذي";
      bodyText = `اعتمد <strong>${escapeHtml(reqData.executive_approver_name) || "المدير العام التنفيذي"}</strong> طلب الشراء المباشر رقم <strong>${escapeHtml(reqData.request_number)}</strong>.${
        reqData.executive_notes
          ? `<br/><br/><div style="padding: 12px 16px; background: #F8FAFC; border-right: 4px solid #C5A059; border-radius: 8px; font-weight: 700; color: #1e293b;">ملاحظات المعتمد: ${escapeHtml(reqData.executive_notes)}</div>`
          : ""
      }<br/><br/>الطلب الآن بانتظار الإقفال من إدارة المشتريات والعقود بعد التأكد من اكتمال إجراءاته ومستنداته.`;
    }

    if (action === "executive_rejected") {
      targetEmail = reqData.requester_email;
      targetName = reqData.requester_name;
      extraRecipients = [reqData.assigned_specialist_email].filter(
        (e: string) => e && e !== targetEmail
      );

      subject = `عدم اعتماد طلب الشراء المباشر: ${reqData.request_title}`;
      headerTitle = "عدم اعتماد المدير العام التنفيذي";
      bodyText = `نود إفادتكم بأن طلب الشراء المباشر رقم <strong>${escapeHtml(reqData.request_number)}</strong> لم يُعتمد من <strong>${escapeHtml(reqData.executive_approver_name) || "المدير العام التنفيذي"}</strong>.<br/><br/><div style="padding: 12px 16px; background: #fef2f2; border-right: 4px solid #ef4444; border-radius: 8px; font-weight: 700; color: #991b1b;">أسباب عدم الاعتماد: ${escapeHtml(reqData.executive_notes) || "غير مذكورة"}</div>`;
    }

    if (action === "request_closed") {
      targetEmail = reqData.requester_email;
      targetName = reqData.requester_name;
      extraRecipients = [reqData.assigned_specialist_email].filter(
        (e: string) => e && e !== targetEmail
      );

      subject = `اكتمال واعتماد طلب الشراء المباشر: ${reqData.request_title}`;
      headerTitle = "اكتمال إجراءات الطلب";
      bodyText = `اكتملت إجراءات طلب الشراء المباشر رقم <strong>${escapeHtml(reqData.request_number)}</strong> واعتُمد من <strong>${escapeHtml(reqData.executive_approver_name) || "المدير العام التنفيذي"}</strong>، ثم أُقفل من إدارة المشتريات والعقود.${
        reqData.closure_notes
          ? `<br/><br/><div style="padding: 12px 16px; background: #ecfdf5; border-right: 4px solid #059669; border-radius: 8px; font-weight: 700; color: #065f46;">ملاحظات الإقفال: ${escapeHtml(reqData.closure_notes)}</div>`
          : ""
      }`;
    }

    if (action === "returned_by_admin") {
      targetEmail = reqData.requester_email;
      targetName = reqData.requester_name;
      subject = `إرجاع طلب الشراء المباشر للتعديل: ${reqData.request_title}`;
      headerTitle = "إرجاع الطلب للتعديل";
      bodyText = `أرجع مدير المشتريات والعقود طلب الشراء المباشر رقم <strong>${escapeHtml(reqData.request_number)}</strong> لإجراء التعديلات المطلوبة.<br/><br/><div style="padding: 12px 16px; background: #fffbeb; border-right: 4px solid #f59e0b; border-radius: 8px; font-weight: 700; color: #92400e; white-space: pre-line;">${escapeHtml(reqData.admin_notes) || "يرجى مراجعة وتحديث بيانات الطلب"}</div>`;
    }

    if (action === "reminder") {
      // The reminder always targets whoever the request is waiting on *now*,
      // which the status tells us.
      if (reqData.status === "pending_dept_manager") {
        targetEmail = reqData.dept_manager_email;
        targetName = reqData.dept_manager_name || "مدير الإدارة";
      } else if (reqData.status === "returned_to_requester") {
        targetEmail = reqData.requester_email;
        targetName = reqData.requester_name;
      } else if (reqData.status === "pending_specialist_review") {
        targetEmail = reqData.assigned_specialist_email;
        targetName = reqData.assigned_specialist_name || "أخصائي المشتريات";
      } else if (reqData.status === "pending_committee_secretary") {
        // Nobody is on the attendee list yet at this stage — the request is
        // waiting on the secretary to draft the minutes in the first place.
        const secretaries = await fetchSecretaries();
        targetEmail = secretaries[0]?.email || "";
        targetName = secretaries[0]?.name || "أمين اللجنة";
        extraRecipients = secretaries.slice(1).map((m: { email: string }) => m.email);
      } else if (reqData.status === "pending_committee_approval") {
        // Only chase the members who still haven't acknowledged.
        const pending = (reqData.committee_attendees || [])
          .filter((a: { has_approved?: boolean }) => !a?.has_approved)
          .map((a: { email?: string }) => a?.email)
          .filter(Boolean);
        targetEmail = pending[0] || "";
        targetName = "أعضاء لجنة الشراء المباشر";
        extraRecipients = pending.slice(1);
      } else if (
        reqData.status === "pending_executive_approval" ||
        reqData.status === "pending_admin_approval"
      ) {
        // 'pending_admin_approval' is the retired status — anything still on it
        // is waiting on the executive director too.
        const executive = await fetchActiveExecutive();
        targetEmail = executive?.email || "";
        targetName = executive?.name || "المدير العام التنفيذي";
      } else if (
        reqData.status === "pending_procurement_assign" ||
        reqData.status === "pending_closure"
      ) {
        const adminEmails = await fetchAdminEmails();
        targetEmail = adminEmails[0] || "";
        targetName = "مدير المشتريات والعقود";
        extraRecipients = adminEmails.slice(1);
      }

      if (!targetEmail) {
        return NextResponse.json({
          success: false,
          message: "لا يوجد مستلم للتذكير في هذه المرحلة",
        });
      }

      subject = `تذكير بطلب شراء مباشر بانتظار إجراءكم: ${reqData.request_title}`;
      headerTitle = "تذكير بإجراء مطلوب";
      bodyText = `هذا تذكير بأن طلب الشراء المباشر رقم <strong>${escapeHtml(reqData.request_number)}</strong> ما زال بانتظار إجراءكم، ولم يُتخذ بشأنه قرار حتى الآن. نأمل الاطلاع عليه في أقرب وقت.`;
    }

    if (action === "created" || action === "pending_dept_manager") {
      targetEmail = reqData.dept_manager_email;
      targetName = reqData.dept_manager_name || "مدير الإدارة";
      subject = `طلب اعتماد مبرر شراء مباشر جديد: ${reqData.request_title}`;
      headerTitle = "طلب اعتماد مبرر شراء مباشر";
      bodyText = `قام الموظف <strong>${escapeHtml(reqData.requester_name)}</strong> برفع مبرر شراء مباشر جديد ويتطلب مراجعتكم واعتمادكم للمضي قدماً في إجراءات الشراء.`;
    } else if (action === "dept_manager_approved") {
      targetEmail = reqData.requester_email;
      targetName = reqData.requester_name;
      subject = `تمت موافقة مدير الإدارة على طلبك: ${reqData.request_title}`;
      headerTitle = "موافقة مدير الإدارة";
      bodyText = `تمت الموافقة على طلبك من قِبل مدير الإدارة <strong>${escapeHtml(reqData.dept_manager_name) || ""}</strong> وتم تحويل الطلب إلى إدارة المشتريات والعقود للدراسة والتدقيق.`;
    } else if (action === "dept_manager_returned") {
      targetEmail = reqData.requester_email;
      targetName = reqData.requester_name;
      subject = `إرجاع طلب الشراء المباشر للتعديل: ${reqData.request_title}`;
      headerTitle = "إرجاع الطلب للتعديل";
      bodyText = `قام مدير الإدارة <strong>${escapeHtml(reqData.dept_manager_name) || ""}</strong> بإرجاع طلب الشراء المباشر رقم <strong>${escapeHtml(reqData.request_number)}</strong> لإجراء التعديلات التالية:<br/><br/><div style="padding: 12px 16px; background: #fffbeb; border-right: 4px solid #f59e0b; border-radius: 8px; font-weight: 700; color: #92400e;">${escapeHtml(reqData.dept_manager_notes) || "يرجى مراجعة وتحديث مبررات الطلب"}</div>`;
    } else if (action === "dept_manager_rejected") {
      targetEmail = reqData.requester_email;
      targetName = reqData.requester_name;
      subject = `عدم الموافقة على طلب الشراء المباشر: ${reqData.request_title}`;
      headerTitle = "رفض مبرر الشراء المباشر";
      bodyText = `نود إفادتكم بأنه تم رفض طلب الشراء المباشر رقم <strong>${escapeHtml(reqData.request_number)}</strong> من قِبل مدير الإدارة.<br/><br/><div style="padding: 12px 16px; background: #fef2f2; border-right: 4px solid #ef4444; border-radius: 8px; font-weight: 700; color: #991b1b;">أسباب وتبريرات الرفض: ${escapeHtml(reqData.dept_manager_notes) || "غير معتمد"}</div>`;
    } else if (action === "admin_approved") {
      targetEmail = reqData.requester_email;
      targetName = reqData.requester_name;
      subject = `تم الاعتماد النهائي للطلب: ${reqData.request_title}`;
      headerTitle = "الاعتماد النهائي لمبرر الشراء المباشر";
      bodyText = `نود إفادتكم بأنه تم الاعتماد النهائي لمبرر الشراء المباشر رقم <strong>${escapeHtml(reqData.request_number)}</strong> بنجاح.`;
    }

    if (!targetEmail) {
      return NextResponse.json({ success: true, message: "No target email specified" });
    }

    const sendResult = await resend.emails.send({
      from: RESEND_FROM_EMAIL,
      to: extraRecipients.length > 0 ? [targetEmail, ...extraRecipients] : targetEmail,
      subject: subject,
      html: `
        <div dir="rtl" style="font-family: 'Segoe UI', Tahoma, Arial, sans-serif; background-color: #F8FAFC; padding: 32px 16px;">
          <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width: 520px; margin: 0 auto; background: #ffffff; border-radius: 20px; overflow: hidden; border: 1px solid #e2e8f0; box-shadow: 0 4px 12px rgba(0,0,0,0.03);">
            <tr>
              <td style="background-color: #0D4435; padding: 28px 24px; text-align: center;">
                <h2 style="color: #ffffff; font-size: 20px; font-weight: 900; margin: 0 0 6px;">نظام قيّم</h2>
                <p style="color: #C5A059; font-size: 13px; font-weight: 700; margin: 0;">${headerTitle}</p>
              </td>
            </tr>
            <tr>
              <td style="padding: 32px 24px;">
                <p style="font-size: 15px; color: #111827; font-weight: 700; margin: 0 0 16px;">مرحباً <strong>${escapeHtml(targetName)}</strong>،</p>
                <p style="font-size: 13px; color: #374151; line-height: 1.8; margin: 0 0 24px;">
                  ${bodyText}
                </p>
                
                <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background: #F8FAFC; border: 1px solid #e2e8f0; border-radius: 12px; margin-bottom: 24px;">
                  <tr>
                    <td style="padding: 12px 16px; font-size: 12px; color: #64748b; font-weight: 700;">رقم الطلب</td>
                    <td style="padding: 12px 16px; font-size: 13px; color: #0D4435; font-weight: 900; text-align: left;">${escapeHtml(reqData.request_number)}</td>
                  </tr>
                  <tr>
                    <td style="padding: 12px 16px; font-size: 12px; color: #64748b; font-weight: 700; border-top: 1px solid #e2e8f0;">عنوان الطلب</td>
                    <td style="padding: 12px 16px; font-size: 13px; color: #1e293b; font-weight: 800; text-align: left; border-top: 1px solid #e2e8f0;">${escapeHtml(reqData.request_title)}</td>
                  </tr>
                  <tr>
                    <td style="padding: 12px 16px; font-size: 12px; color: #64748b; font-weight: 700; border-top: 1px solid #e2e8f0;">التكلفة التقديرية</td>
                    <td style="padding: 12px 16px; font-size: 13px; color: #C5A059; font-weight: 900; text-align: left; border-top: 1px solid #e2e8f0;">${Number(reqData.estimated_cost).toLocaleString()} ريال</td>
                  </tr>
                  <tr>
                    <td style="padding: 12px 16px; font-size: 12px; color: #64748b; font-weight: 700; border-top: 1px solid #e2e8f0;">صاحب الطلب</td>
                    <td style="padding: 12px 16px; font-size: 13px; color: #1e293b; font-weight: 700; text-align: left; border-top: 1px solid #e2e8f0;">${escapeHtml(reqData.requester_name)} (${escapeHtml(reqData.department) || ""})</td>
                  </tr>
                </table>

                <div style="text-align: center; margin: 32px 0 16px;">
                  <a href="${requestLink}" target="_blank" style="background-color: #0D4435; color: #ffffff; padding: 14px 32px; border-radius: 12px; font-size: 14px; font-weight: 800; text-decoration: none; display: inline-block; box-shadow: 0 2px 6px rgba(13, 68, 53, 0.2);">
                    عرض الطلب واتخاذ الإجراء
                  </a>
                </div>
              </td>
            </tr>
            <tr>
              <td style="padding: 16px 24px; background: #F8FAFC; text-align: center; border-top: 1px solid #e2e8f0; font-size: 11px; color: #94a3b8; font-weight: 600;">
                هذا البريد تم إرساله تلقائياً من نظام قيّم لإدارة المشتريات والعقود.
              </td>
            </tr>
          </table>
        </div>
      `,
    });

    // resend.emails.send() resolves with { data, error } instead of throwing,
    // so a rejected send (unverified domain, blocked recipient, rate limit)
    // used to be reported here as a success and vanish silently.
    if (sendResult.error) {
      console.error("Resend rejected the direct purchase notification:", sendResult.error);
      return NextResponse.json(
        {
          success: false,
          error: sendResult.error.message || "تعذّر إرسال البريد",
        },
        { status: 502 }
      );
    }

    return NextResponse.json({ success: true });
  } catch (err: any) {
    console.error("Direct purchase notification error:", err);
    return NextResponse.json({ error: err?.message || "Failed to send notification" }, { status: 500 });
  }
}
