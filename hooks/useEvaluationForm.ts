import { useState } from "react";
import { toast } from "sonner";
import { normalizeEmail } from "@/lib/text-utils";

export function useEvaluationForm(evaluations: any[], setEvaluations: any, saveEvaluation: any) {
  const [form, setForm] = useState({
    prNumber: "",
    projectName: "",
    deadline: "",
    type: "GENERAL",
    vendors: [{ name: "", attachmentName: "" }],
    evaluatedItems: [""],
    evfCriteria: [{ title: "", weight: "" }],
    evaluators: [{ name: "", email: "", isPM: true }],
  });
  
  const [step, setStep] = useState(1);
  const [editingEval, setEditingEval] = useState<any>(null);
  const [isModalOpen, setIsModalOpen] = useState(false);
  const [evfTemplates, setEvfTemplates] = useState<any[]>([]);
  const [newTemplateName, setNewTemplateName] = useState("");
  const [selectedTemplateId, setSelectedTemplateId] = useState("");

  const handleVendorChange = (index: number, field: string, value: string) => {
    const newVendors = [...form.vendors];
    (newVendors[index] as any)[field] = value;
    setForm({ ...form, vendors: newVendors });
  };

  // Keeps the raw File in memory (never sent as JSON) alongside the display
  // name — the actual upload happens on submit, once the evaluation id
  // exists (see hooks/useEvaluations.ts's insertVendorsWithAttachments).
  const handleVendorFile = (index: number, file: File | null) => {
    const newVendors = [...form.vendors] as any[];
    newVendors[index] = {
      ...newVendors[index],
      attachmentFile: file,
      attachmentName: file?.name || newVendors[index].attachmentName,
    };
    setForm({ ...form, vendors: newVendors });
  };

  const addVendor = () =>
    setForm({
      ...form,
      vendors: [...form.vendors, { name: "", attachmentName: "" }],
    });

  const removeVendor = (index: number) => {
    const newVendors = form.vendors.filter((_, i) => i !== index);
    setForm({
      ...form,
      vendors: newVendors.length ? newVendors : [{ name: "", attachmentName: "" }],
    });
  };

  const handleItemChange = (index: number, value: string) => {
    const newItems = [...form.evaluatedItems];
    newItems[index] = value;
    setForm({ ...form, evaluatedItems: newItems });
  };

  const addItem = () =>
    setForm({ ...form, evaluatedItems: [...form.evaluatedItems, ""] });

  const removeItem = (index: number) => {
    const newItems = form.evaluatedItems.filter((_, i) => i !== index);
    setForm({ ...form, evaluatedItems: newItems.length ? newItems : [""] });
  };

  const handleEvfChange = (index: number, field: string, value: string) => {
    const newCriteria = [...form.evfCriteria];
    (newCriteria[index] as any)[field] = value;
    setForm({ ...form, evfCriteria: newCriteria });
  };

  const addEvfItem = () =>
    setForm({
      ...form,
      evfCriteria: [...form.evfCriteria, { title: "", weight: "" }],
    });

  const removeEvfItem = (index: number) => {
    const newCriteria = form.evfCriteria.filter((_, i) => i !== index);
    setForm({
      ...form,
      evfCriteria: newCriteria.length ? newCriteria : [{ title: "", weight: "" }],
    });
  };

  const currentTotalWeight = form.evfCriteria.reduce(
    (sum, item) => sum + (parseFloat(item.weight) || 0),
    0,
  );

  const handleSaveTemplate = () => {
    if (!newTemplateName.trim()) {
      toast.error("يرجى إدخال اسم للقالب أولاً.");
      return;
    }
    const cleanedCriteria = form.evfCriteria.filter(
      (i) => i.title.trim() !== "" && i.weight !== "",
    );
    if (cleanedCriteria.length === 0) {
      toast.error("يرجى إضافة معايير فنية لكي يتم حفظها كقالب.");
      return;
    }
    const newTemplate = {
      id: Date.now().toString(),
      name: newTemplateName,
      criteria: cleanedCriteria,
    };
    setEvfTemplates([...evfTemplates, newTemplate]);
    setNewTemplateName("");
    toast.success("تم حفظ القالب بنجاح.");
  };

  const handleLoadTemplate = (templateId: string) => {
    if (!templateId) return;
    const tmpl = evfTemplates.find((t) => t.id === templateId);
    if (tmpl) {
      setForm({ ...form, evfCriteria: [...tmpl.criteria] });
      toast.success(`تم إدراج معايير قالب: \${tmpl.name}`);
    }
  };

  const handleEvaluatorChange = (index: number, field: string, value: string) => {
    const newEvals = [...form.evaluators];
    (newEvals[index] as any)[field] = value;
    setForm({ ...form, evaluators: newEvals });
  };

  // Fills name + email together from a directory pick — a single setForm call
  // avoids the stale-closure issue of calling handleEvaluatorChange twice in
  // the same event.
  const handleEvaluatorSelect = (index: number, employee: { name: string; email: string }) => {
    const newEvals = [...form.evaluators];
    newEvals[index] = { ...newEvals[index], name: employee.name, email: employee.email };
    setForm({ ...form, evaluators: newEvals });
  };

  const handleSetPM = (index: number) => {
    const newEvals = form.evaluators.map((ev, i) => ({
      ...ev,
      isPM: i === index,
    }));
    setForm({ ...form, evaluators: newEvals });
  };

  const addEvaluator = () =>
    setForm({
      ...form,
      evaluators: [...form.evaluators, { name: "", email: "", isPM: false }],
    });

  const removeEvaluator = (index: number) => {
    const newEvals = form.evaluators.filter((_, i) => i !== index);
    if (newEvals.length > 0 && !newEvals.some((ev) => ev.isPM)) {
      newEvals[0].isPM = true;
    }
    setForm({
      ...form,
      evaluators: newEvals.length ? newEvals : [{ name: "", email: "", isPM: true }],
    });
  };

  // EVF scores are weighted by these numbers, so anything other than exactly
  // 100 skews every vendor's final score (finding #13 in
  // docs/security-remediation-plan.md). The tolerance absorbs float sums such
  // as 33.3 + 33.3 + 33.4.
  const rejectBadEvfWeights = () => {
    if (form.type !== "EVF" || Math.abs(currentTotalWeight - 100) < 0.01) return false;
    toast.error(
      `يجب أن يكون مجموع أوزان المعايير 100% (المجموع الحالي ${Math.round(currentTotalWeight * 100) / 100}%)`,
    );
    return true;
  };

  const handleCreateRequest = (e: any) => {
    e.preventDefault();
    if (rejectBadEvfWeights()) return;
    setStep(2);
  };

  // An evaluator is found by email (/my-tasks, /eval/[id], the notification),
  // and each submission is stored under the evaluator's position in this
  // list, so every evaluator needs an email and the same person can't appear
  // twice: the second slot would never be filled and the request would never
  // reach EVALUATED (finding #12). Emails are saved trimmed and lower-cased.
  const prepareEvaluators = () => {
    const evaluators = form.evaluators
      .filter((ev) => ev.name.trim())
      .map((ev) => ({ ...ev, email: normalizeEmail(ev.email) }));

    const missing = evaluators.find((ev) => !ev.email);
    if (missing) {
      toast.error(`يرجى إدخال البريد الإلكتروني للمقيّم: ${missing.name.trim()}`);
      return null;
    }

    const duplicate = evaluators.find(
      (ev, i) => evaluators.findIndex((other) => other.email === ev.email) !== i,
    );
    if (duplicate) {
      toast.error(`البريد ${duplicate.email} مكرر في قائمة المقيّمين — لا يمكن إضافة نفس المقيّم مرتين`);
      return null;
    }

    return evaluators;
  };

  const handleFinalSave = (e: any) => {
    e.preventDefault();
    if (rejectBadEvfWeights()) {
      setStep(1);
      return;
    }
    const evaluators = prepareEvaluators();
    if (!evaluators) return;
    if (editingEval) {
      const updatedEntry = {
        ...editingEval,
        prNumber: form.prNumber,
        projectName: form.projectName,
        deadline: form.deadline,
        vendors: form.vendors.filter((v) => v.name.trim()),
        evaluatedItems: form.type === "GENERAL" ? form.evaluatedItems.filter(i => i.trim()) : [],
        evfCriteria: form.type === "EVF" ? form.evfCriteria : [],
        evaluators,
      };
      saveEvaluation(updatedEntry, true);
    } else {
      const newEval = {
        prNumber: form.prNumber,
        projectName: form.projectName,
        deadline: form.deadline,
        vendors: form.vendors.filter((v) => v.name.trim()),
        type: form.type,
        evaluatedItems: form.type === "GENERAL" ? form.evaluatedItems.filter(i => i.trim()) : [],
        evfCriteria: form.type === "EVF" ? form.evfCriteria : [],
        evaluators,
        status: "قيد التجهيز",
        itemEvaluations: {},
      };
      saveEvaluation(newEval, false);
    }
    setIsModalOpen(false);
    setEditingEval(null);
    setStep(1);
  };

  const handleEdit = (ev: any) => {
    setEditingEval(ev);
    // `ev.evaluators` comes straight from the DB row (snake_case `is_pm`),
    // not through mapEvaluationRow's camelCase shape — normalize here so the
    // PM radio's `checked` prop is always a defined boolean, never undefined.
    const evaluators = ev.evaluators?.length
      ? ev.evaluators.map((e: any) => ({ ...e, isPM: e.isPM ?? e.is_pm ?? false }))
      : [{ name: ev.evaluatorName || "", email: ev.evaluatorEmail || "", isPM: true }];
    if (!evaluators.some((e: any) => e.isPM)) evaluators[0].isPM = true;

    setForm({
      type: ev.type || "GENERAL",
      prNumber: ev.prNumber || "",
      projectName: ev.projectName || "",
      deadline: ev.deadline || "",
      vendors: ev.vendors?.length ? ev.vendors : [{ name: ev.vendorName || "", attachmentName: ev.attachmentName || "" }],
      evaluatedItems: ev.evaluatedItems?.length ? ev.evaluatedItems : [""],
      evfCriteria: ev.evfCriteria?.length ? ev.evfCriteria : [{ title: "", weight: "" }],
      evaluators,
    });
    setStep(1);
    setIsModalOpen(true);
  };

  const openCreateModal = (type: "GENERAL" | "EVF" | "VENDOR_PERFORMANCE") => {
    setEditingEval(null);
    setForm({
      type,
      prNumber: "",
      projectName: "",
      deadline: "",
      vendors: [{ name: "", attachmentName: "" }],
      evaluatedItems: [""],
      evfCriteria: [{ title: "", weight: "" }],
      evaluators: [{ name: "", email: "", isPM: true }],
    });
    setSelectedTemplateId("");
    setStep(1);
    setIsModalOpen(true);
  };

  return {
    form,
    setForm,
    step,
    setStep,
    editingEval,
    setEditingEval,
    isModalOpen,
    setIsModalOpen,
    evfTemplates,
    setEvfTemplates,
    newTemplateName,
    setNewTemplateName,
    selectedTemplateId,
    setSelectedTemplateId,
    handleVendorChange,
    handleVendorFile,
    addVendor,
    removeVendor,
    handleItemChange,
    addItem,
    removeItem,
    handleEvfChange,
    addEvfItem,
    removeEvfItem,
    currentTotalWeight,
    handleSaveTemplate,
    handleLoadTemplate,
    handleEvaluatorChange,
    handleEvaluatorSelect,
    handleSetPM,
    addEvaluator,
    removeEvaluator,
    handleCreateRequest,
    handleFinalSave,
    handleEdit,
    openCreateModal
  };
}
