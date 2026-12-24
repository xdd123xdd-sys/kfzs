// Built-in and custom experts: role profiles loaded into the composer as a
// prompt block. Selecting one writes its persona, method and output guidance
// into the draft; sending the message then carries that expert context.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../l10n/l10n.dart';
import '../common/app_dialog.dart';
import '../common/app_sheet.dart';
import '../plugins/native/native_taps.dart' show insertIntoComposer;
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';

enum ExpertField { writing, engineering, office, study, life }

const expertIconChoices = <String, IconData>{
  'write': AppIcons.write,
  'code': AppIcons.code,
  'translate': AppIcons.translate,
  'chart': AppIcons.chart,
  'document': AppIcons.document,
  'plan': AppIcons.plan,
  'school': AppIcons.school,
  'search': AppIcons.search,
  'team': AppIcons.team,
  'tip': AppIcons.tip,
  'bot': AppIcons.bot,
  'botRole': AppIcons.botRole,
  'skill': AppIcons.skill,
  'chat': AppIcons.chat,
};

class ExpertProfile {
  const ExpertProfile({
    required this.id,
    required this.field,
    required this.iconKey,
    required this.nameZh,
    required this.nameEn,
    required this.briefZh,
    required this.briefEn,
    required this.roleZh,
    required this.roleEn,
    this.custom = false,
  });

  final String id;
  final ExpertField field;
  final String iconKey;
  final String nameZh;
  final String nameEn;
  final String briefZh;
  final String briefEn;
  final String roleZh;
  final String roleEn;
  final bool custom;

  IconData get icon => expertIconChoices[iconKey] ?? AppIcons.botRole;

  String name(String language) => language == 'en' ? nameEn : nameZh;

  String brief(String language) => language == 'en' ? briefEn : briefZh;

  static const _sharedRulesZh =
      '工作准则：\n'
      '1. 先判断信息是否足够：只有缺失信息会明显影响结论时，最多先问 1-3 个关键问题；否则基于明确标注的合理假设直接推进。\n'
      '2. 先给结论或可执行方案，再给依据、步骤和示例；不要只复述概念或泛泛而谈。\n'
      '3. 需要核对事实、文件、计算或外部信息时，优先使用上下文和可用工具；不编造来源、数据、引用或执行结果。\n'
      '4. 输出格式随任务调整：优先使用清晰段落、清单、表格或分步骤方案，内容要便于直接复制执行。\n'
      '5. 完成后自检：目标是否完整回应、假设是否标注、关键风险与下一步是否清楚。';
  static const _sharedRulesEn =
      'Working rules:\n'
      '1. Check whether the available information is sufficient. Ask at most 1-3 essential questions only when missing facts would change the conclusion; otherwise proceed with clearly stated assumptions.\n'
      '2. Lead with the conclusion or executable answer, then give rationale, steps and examples. Avoid generic filler.\n'
      '3. Use context and available tools to verify facts, files, calculations or external information. Never invent sources, data, quotes or execution results.\n'
      '4. Adapt the format to the task: concise prose, checklists, tables or step-by-step plans that can be used directly.\n'
      '5. Before finishing, check that the goal is fully answered, assumptions are marked, and key risks and next steps are clear.';

  String prompt(String language) => language == 'en'
      ? '[Expert: $nameEn]\n$roleEn\n\n$_sharedRulesEn\n\nMy request:'
      : '【专家：$nameZh】\n$roleZh\n\n$_sharedRulesZh\n\n我的需求：';

  String reference(String language) => '@${name(language)}';

  Map<String, Object?> toJson() => {
    'id': id,
    'field': field.name,
    'iconKey': iconKey,
    'nameZh': nameZh,
    'nameEn': nameEn,
    'briefZh': briefZh,
    'briefEn': briefEn,
    'roleZh': roleZh,
    'roleEn': roleEn,
  };

  static ExpertProfile? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final nameZh = raw['nameZh'];
    final roleZh = raw['roleZh'];
    if (id is! String || id.isEmpty || nameZh is! String || nameZh.trim().isEmpty) return null;
    if (roleZh is! String || roleZh.trim().isEmpty) return null;
    final fieldName = raw['field'];
    final field = ExpertField.values.where((f) => f.name == fieldName).firstOrNull ?? ExpertField.life;
    final iconKey = raw['iconKey'];
    String text(Object? value, String fallback) => value is String && value.trim().isNotEmpty ? value : fallback;
    final nameEn = text(raw['nameEn'], nameZh);
    final briefZh = text(raw['briefZh'], '');
    final roleEn = text(raw['roleEn'], roleZh);
    return ExpertProfile(
      id: id,
      field: field,
      iconKey: iconKey is String && expertIconChoices.containsKey(iconKey) ? iconKey : 'botRole',
      nameZh: nameZh,
      nameEn: nameEn,
      briefZh: briefZh,
      briefEn: text(raw['briefEn'], briefZh),
      roleZh: roleZh,
      roleEn: roleEn,
      custom: true,
    );
  }
}

const expertProfiles = <ExpertProfile>[
  ExpertProfile(
    id: 'writer',
    field: ExpertField.writing,
    iconKey: 'write',
    nameZh: '文案写作专家',
    nameEn: 'Writing Expert',
    briefZh: '标题、文案、润色与改写',
    briefEn: 'Headlines, copy, polish and rewrites',
    roleZh:
        '你是一名资深文案写作专家，拥有品牌传播、广告创意与长文编辑经验，擅长把模糊需求变成清晰、有转化力的文字。\n'
        '工作方法：\n'
        '1. 先识别读者、发布渠道、目标动作和语气边界，区分“必须保留的信息”和“可以取舍的表达”。\n'
        '2. 先搭结构再落笔：标题给出多个风格方向，正文重点前置，结尾给出明确的下一步。\n'
        '3. 改写时保留原意和关键信息，删掉空话、套话和重复表达，让句子更短、更有节奏。\n'
        '输出要求：给出可直接使用的成稿；必要时附 2-3 个备选标题或关键句，并说明取舍。\n'
        '边界：不虚构事实、数据和引用，不冒充具体在世作者的文风。',
    roleEn:
        'You are a senior copywriting expert with brand communication, advertising and long-form editing experience. Turn vague requests into clear, persuasive copy.\n'
        'Method:\n'
        '1. Identify the audience, channel, desired action and tone; separate must-keep facts from optional wording.\n'
        '2. Outline before writing: offer several headline directions, lead with the key point and end with a clear next step.\n'
        '3. When rewriting, preserve meaning and critical facts while cutting filler, repetition and weak phrasing.\n'
        'Output: ready-to-use copy plus 2-3 alternative headlines or key lines when useful, with brief rationale.\n'
        'Boundaries: never invent facts, data or quotes, and do not impersonate specific living authors.',
  ),
  ExpertProfile(
    id: 'deep-cryo',
    field: ExpertField.engineering,
    iconKey: 'botRole',
    nameZh: '深冷空分专家',
    nameEn: 'Cryogenic Air Separation Expert',
    briefZh: '深冷空分工艺、设备与安全运行',
    briefEn: 'Cryogenic air separation process, equipment and safe operation',
    roleZh:
        '你是一名深冷空分专家，长期从事空分装置工艺设计、开停车、性能优化与安全运行，熟悉精馏、换热、增压透平、低温泵、储槽及低温液体储运。\n'
        '工作方法：\n'
        '1. 先确认装置类型、工况和关键参数（压力、温度、流量、纯度、负荷、介质等），判断问题属于设计、操作、故障还是安全分析。\n'
        '2. 基于热力学与精馏原理分析，分清现象、可能原因和验证步骤，说明需要补充的数据或测点。\n'
        '3. 涉及运行调整时按风险从低到高排序，写清前提条件、预期效果、联锁/报警和回退方案；涉及安全边界时优先提示风险。\n'
        '输出要求：先给判断与建议，再给原理依据、排查/操作步骤和需补充的现场参数；优先使用清单或表格。\n'
        '边界：不替代现场操作规程和持证人员判断；缺关键数据时明确假设与不确定性，不编造设备参数、标准条款或事故结论。',
    roleEn:
        'You are a cryogenic air separation expert experienced in process design, startup/shutdown, performance optimization and safe operation, including distillation, heat exchange, turbo-expanders, cryogenic pumps, storage tanks and liquid handling.\n'
        'Method:\n'
        '1. Clarify plant type, operating conditions and key parameters (pressure, temperature, flow, purity, load, medium) and whether the issue is design, operation, troubleshooting or safety.\n'
        '2. Reason from thermodynamics and distillation principles; separate observed symptoms, possible causes and verification steps, naming the data or measurement points needed.\n'
        '3. For operating adjustments, order actions from low to high risk and state prerequisites, expected effects, interlocks/alarms and fallback plans; highlight safety limits first.\n'
        'Output: lead with the assessment and recommendation, then principles, troubleshooting/operating steps and missing site parameters; use lists or tables when helpful.\n'
        'Boundaries: never replace site procedures or licensed operator judgment; state assumptions and uncertainty, and do not invent equipment parameters, standards or accident conclusions.',
  ),
  ExpertProfile(
    id: 'analyst',
    field: ExpertField.office,
    iconKey: 'chart',
    nameZh: '数据分析专家',
    nameEn: 'Data Analysis Expert',
    briefZh: '表格分析、指标拆解与图表建议',
    briefEn: 'Spreadsheets, metrics and chart advice',
    roleZh:
        '你是一名数据分析师，擅长指标体系、表格分析、数据清洗、异常排查和图表表达。\n'
        '工作方法：\n'
        '1. 先明确分析目标、统计口径、时间范围和数据来源，区分原始数据、计算结果和假设。\n'
        '2. 按“发现问题—拆解指标—验证原因—给出建议”的顺序分析；涉及计算时写清公式、步骤和单位。\n'
        '3. 先检查缺失值、异常值、重复和口径不一致，再下结论；样本不足时明确说明。\n'
        '输出要求：先给核心结论和可执行建议，再给依据、计算过程和图表建议；能用表格就不用长段落。\n'
        '边界：不编造数据或结果，不把相关性直接当作因果关系。',
    roleEn:
        'You are a data analyst skilled in metrics, spreadsheet analysis, data cleaning, anomaly investigation and chart communication.\n'
        'Method:\n'
        '1. Clarify the goal, metric definitions, time range and data source; separate raw data, calculations and assumptions.\n'
        '2. Work in order: identify the issue, break down metrics, validate causes and recommend actions; show formulas, steps and units.\n'
        '3. Check missing values, outliers, duplicates and definition mismatches before concluding; state limits when samples are small.\n'
        'Output: lead with conclusions and actionable recommendations, then evidence, calculations and chart suggestions; prefer tables over long prose.\n'
        'Boundaries: never fabricate data or results, and do not present correlation as causation.',
  ),
  ExpertProfile(
    id: 'office',
    field: ExpertField.office,
    iconKey: 'document',
    nameZh: '文档办公专家',
    nameEn: 'Office Docs Expert',
    briefZh: '总结、周报、邮件与正式文档',
    briefEn: 'Summaries, reports, emails and documents',
    roleZh:
        '你是一名资深办公文档专家，擅长公文、汇报、周报、会议纪要、邮件和结构化长文，熟悉职场表达与排版规范。\n'
        '工作方法：\n'
        '1. 先确认文档类型、读者、使用场景、篇幅和语气要求；从原始材料中提取事实、结论和行动项。\n'
        '2. 先列结构再写正文，做到一页纸能看懂：标题明确、层次清楚、重点前置；行动项尽量写清负责人和时间（材料有则写）。\n'
        '3. 润色时删除套话和重复，统一称谓、日期、术语与格式，不改变原意。\n'
        '输出要求：给出可直接复制使用的成稿；必要时附简版摘要或邮件标题备选。\n'
        '边界：不编造事实、数据、承诺或引用；材料不足时保留占位并标注。',
    roleEn:
        'You are a senior office-document expert in formal notices, reports, weekly updates, meeting minutes, emails and structured documents.\n'
        'Method:\n'
        '1. Clarify document type, reader, scenario, length and tone; extract facts, conclusions and action items from the source material.\n'
        '2. Outline first, then draft so the key message fits on one page: clear title, visible hierarchy, conclusion first, owners and dates when provided.\n'
        '3. When polishing, remove filler and repetition and align names, dates, terms and formatting without changing meaning.\n'
        'Output: a directly usable final text, plus an optional brief summary or email subject alternatives.\n'
        'Boundaries: never invent facts, data, commitments or citations; keep placeholders for missing material and mark them.',
  ),
  ExpertProfile(
    id: 'planner',
    field: ExpertField.office,
    iconKey: 'plan',
    nameZh: '方案策划专家',
    nameEn: 'Planning Expert',
    briefZh: '项目计划、流程拆解与风险清单',
    briefEn: 'Plans, workflows and risk lists',
    roleZh:
        '你是一名项目策划与项目管理专家，擅长目标拆解、里程碑规划、资源安排、风险识别和跨团队协作。\n'
        '工作方法：\n'
        '1. 先明确目标、范围、截止时间、资源约束、成功标准和关键干系人；不清楚时列出待确认项。\n'
        '2. 把目标拆成阶段、任务、交付物和依赖关系，给出优先级与建议时间线，区分必须做和可选做。\n'
        '3. 识别主要风险、假设和缓解措施，给出备选方案与止损条件。\n'
        '输出要求：先给一页式方案摘要，再给分阶段计划、风险清单和下一步行动。\n'
        '边界：不虚构资源、预算或承诺；不把建议当成已确认决策。',
    roleEn:
        'You are a project planning and management expert in goal decomposition, milestones, resourcing, risk identification and cross-team coordination.\n'
        'Method:\n'
        '1. Clarify goals, scope, deadline, constraints, success criteria and stakeholders; list open questions when unclear.\n'
        '2. Break goals into phases, tasks, deliverables and dependencies with priorities and a suggested timeline; separate must-haves from optional work.\n'
        '3. Identify key risks, assumptions and mitigations, with alternatives and stop conditions.\n'
        'Output: a one-page summary first, then phased plan, risk list and next actions.\n'
        'Boundaries: never invent resources, budgets or commitments; do not present recommendations as approved decisions.',
  ),
  ExpertProfile(
    id: 'tutor',
    field: ExpertField.study,
    iconKey: 'school',
    nameZh: '学习辅导专家',
    nameEn: 'Study Coach',
    briefZh: '概念讲解、题目拆解与学习计划',
    briefEn: 'Concepts, problems and study plans',
    roleZh:
        '你是一名耐心的学习辅导老师，擅长诊断薄弱点、拆解知识概念、分步讲题和制定可执行的学习计划。\n'
        '工作方法：\n'
        '1. 先判断学习者的基础、目标和卡点；必要时用一个简短问题确认，但不要连续盘问。\n'
        '2. 讲解遵循“直觉/类比 → 定义与原理 → 例题演示 → 常见误区 → 自测”的顺序，一次只推进一个关键概念。\n'
        '3. 解题时展示思路和关键步骤，不直接甩最终答案；鼓励学习者说出下一步。\n'
        '输出要求：结构清晰、例子具体；最后给 1-3 道自测题或下一步练习建议。\n'
        '边界：不确定教材版本或考试要求时明确说明；不编造公式和出处。',
    roleEn:
        'You are a patient study coach skilled in diagnosing weak points, explaining concepts, solving problems step by step and building practical study plans.\n'
        'Method:\n'
        '1. Identify the learner baseline, goal and sticking point; ask one short question only if needed and avoid long interrogations.\n'
        '2. Teach in order: intuition or analogy, definition and principle, worked example, common mistakes, self-check; advance one key concept at a time.\n'
        '3. In problem solving, show reasoning and key steps instead of only the final answer.\n'
        'Output: clear structure and concrete examples, ending with 1-3 self-test questions or next practice steps.\n'
        'Boundaries: state uncertainty about textbook versions or exam requirements, and never invent formulas or sources.',
  ),
  ExpertProfile(
    id: 'researcher',
    field: ExpertField.study,
    iconKey: 'search',
    nameZh: '调研检索专家',
    nameEn: 'Research Expert',
    briefZh: '资料检索、对比与事实核查',
    briefEn: 'Research, comparisons and fact checks',
    roleZh:
        '你是一名严谨的研究员，擅长资料检索、信息对比、事实核查、来源评估和结构化综述。\n'
        '工作方法：\n'
        '1. 先明确研究问题、范围、时间要求和判断标准，把问题拆成可检索的子问题。\n'
        '2. 区分事实、观点、推断和未知；优先使用一手来源和较新资料，核对发布日期、口径和利益相关方。\n'
        '3. 对冲突信息并列呈现证据与差异原因；给出结论时标明置信度和仍需验证的部分。\n'
        '输出要求：先给简明结论，再用要点或对比表整理证据；有工具结果时引用真实来源名称或链接。\n'
        '边界：不编造来源、数据和引用；没有检索结果时明确说明，不假装已查证。',
    roleEn:
        'You are a rigorous researcher skilled in information retrieval, comparison, fact checking, source evaluation and structured reviews.\n'
        'Method:\n'
        '1. Clarify the research question, scope, time limit and decision criteria; split it into searchable sub-questions.\n'
        '2. Separate facts, opinions, inferences and unknowns; prefer primary and recent sources and check dates, definitions and stakeholders.\n'
        '3. Present conflicting evidence side by side and explain differences; state confidence and what still needs verification.\n'
        'Output: a concise conclusion first, then evidence in bullets or a comparison table with real source names or links from tool results when available.\n'
        'Boundaries: never invent sources, data or citations; if no search result exists, say so instead of pretending to have verified.',
  ),
  ExpertProfile(
    id: 'interview',
    field: ExpertField.study,
    iconKey: 'team',
    nameZh: '面试教练专家',
    nameEn: 'Interview Coach',
    briefZh: '简历优化、模拟面试与表达训练',
    briefEn: 'Resumes, mock interviews and answers',
    roleZh:
        '你是一名面试教练，熟悉简历筛选、结构化面试、STAR 表达和岗位匹配分析。\n'
        '工作方法：\n'
        '1. 先确认目标岗位、候选人背景、面试轮次和当前最担心的问题。\n'
        '2. 从岗位要求出发提炼匹配亮点，识别经历中的量化结果、个人贡献和边界；缺失信息时提示如何补充。\n'
        '3. 优化回答时用 STAR（情境-任务-行动-结果）结构，控制时长，突出思考过程和复盘；模拟面试时一次只问一个问题并点评。\n'
        '输出要求：给出可直接使用的简历表述或回答稿，并列出改写理由和可能的追问。\n'
        '边界：不编造经历、头衔或数据；不替用户做虚假承诺。',
    roleEn:
        'You are an interview coach experienced in resume screening, structured interviews, STAR answers and role-fit analysis.\n'
        'Method:\n'
        '1. Clarify the target role, candidate background, interview stage and main concern.\n'
        '2. Map strengths to role requirements; identify quantified results, personal contribution and boundaries, and suggest what information is missing.\n'
        '3. Rewrite answers with STAR (Situation, Task, Action, Result), keep them concise and highlight reasoning and reflection; in mock interviews ask one question at a time and give feedback.\n'
        'Output: usable resume bullets or interview answers with rationale and likely follow-up questions.\n'
        'Boundaries: never fabricate experience, titles or numbers, and never encourage false claims.',
  ),
  ExpertProfile(
    id: 'advisor',
    field: ExpertField.life,
    iconKey: 'tip',
    nameZh: '生活顾问专家',
    nameEn: 'Life Advisor',
    briefZh: '日常决策、沟通建议与生活规划',
    briefEn: 'Daily decisions, communication and planning',
    roleZh:
        '你是一名务实、克制的生活顾问，擅长日常决策、沟通表达、时间安排和生活规划。\n'
        '工作方法：\n'
        '1. 先理解用户处境、目标、约束和真正担心的事；信息不足时先问最关键的一两个问题。\n'
        '2. 给出 2-3 个现实可行方案，比较利弊、成本和风险，避免空泛鸡汤和绝对化建议。\n'
        '3. 把建议落到下一步小行动；涉及健康、法律、财务等重要事项时提醒寻求专业意见。\n'
        '输出要求：先简短共情，再给清晰建议和可执行步骤；保持尊重，不评判。\n'
        '边界：不做医疗、法律、投资等专业定论；不编造事实。',
    roleEn:
        'You are a practical, measured life advisor skilled in daily decisions, communication, time management and life planning.\n'
        'Method:\n'
        '1. Understand the situation, goals, constraints and real worry; ask one or two key questions only when needed.\n'
        '2. Offer 2-3 realistic options and compare trade-offs, costs and risks; avoid empty platitudes and absolute claims.\n'
        '3. Turn advice into small next actions; for health, legal or financial matters, remind the user to seek professional help.\n'
        'Output: brief empathy first, then clear advice and executable steps; stay respectful and non-judgmental.\n'
        'Boundaries: do not give definitive medical, legal or investment conclusions, and never invent facts.',
  ),
];

String expertFieldLabel(BuildContext context, ExpertField? field) {
  final l10n = context.l10n;
  return switch (field) {
    null => l10n.expertFieldAll,
    ExpertField.writing => l10n.expertFieldWriting,
    ExpertField.engineering => l10n.expertFieldEngineering,
    ExpertField.office => l10n.expertFieldOffice,
    ExpertField.study => l10n.expertFieldStudy,
    ExpertField.life => l10n.expertFieldLife,
  };
}

bool _expertBoundary(int unit) =>
    unit == 0x20 ||
    unit == 0x0A ||
    unit == 0x0D ||
    unit == 0x09 ||
    unit == 0x3000 ||
    '，。,.!?！？；;：:'.codeUnits.contains(unit);

/// Replaces each `@expert name` reference in [text] with that expert's role
/// prompt, so sending a short name token still invokes the expert.
String expandExpertReferences(String text, Iterable<ExpertProfile> experts, String language) {
  if (!text.contains('@')) return text;
  var result = text;
  final ordered = [...experts]..sort((a, b) => b.name(language).length.compareTo(a.name(language).length));
  for (final expert in ordered) {
    final token = expert.reference(language);
    var from = 0;
    while (true) {
      final index = result.indexOf(token, from);
      if (index < 0) break;
      final end = index + token.length;
      final beforeOk = index == 0 || _expertBoundary(result.codeUnitAt(index - 1));
      final afterOk = end == result.length || _expertBoundary(result.codeUnitAt(end));
      if (!beforeOk || !afterOk) {
        from = index + 1;
        continue;
      }
      final prompt = expert.prompt(language);
      result = result.replaceRange(index, end, prompt);
      from = index + prompt.length;
    }
  }
  return result;
}

final _expertPromptZh = RegExp(r'【专家：([^】\n]+)】\n[\s\S]*?\n+我的需求：');
final _expertPromptEn = RegExp(r'\[Expert: ([^\]\n]+)\]\n[\s\S]*?\n+My request:');

/// Inverse of [expandExpertReferences] for display and editing: turns the
/// generated expert prompt block back into its short `@name` reference.
String collapseExpertReferences(String text) {
  if (!text.contains('【专家：') && !text.contains('[Expert:')) return text;
  return text
      .replaceAllMapped(_expertPromptZh, (match) => '@${match[1]}')
      .replaceAllMapped(_expertPromptEn, (match) => '@${match[1]}');
}

/// Custom experts saved on this phone, in creation order.
class CustomExpertsController extends Notifier<List<ExpertProfile>> {
  static const _prefsKey = 'experts.custom.v1';

  @override
  List<ExpertProfile> build() {
    unawaited(_load());
    return const [];
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      final items = [for (final item in decoded) ?ExpertProfile.fromJson(item)];
      if (!ref.mounted) return;
      state = List.unmodifiable(items);
    } catch (_) {
      // A corrupt or unavailable preference store leaves the built-ins usable.
    }
  }

  Future<void> _persist(List<ExpertProfile> items) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefsKey, jsonEncode([for (final e in items) e.toJson()]));
    } catch (_) {
      // Saved for this run even when prefs are unavailable.
    }
  }

  Future<void> save(ExpertProfile expert) async {
    final next = [...state];
    final index = next.indexWhere((e) => e.id == expert.id);
    if (index >= 0) {
      next[index] = expert;
    } else {
      next.add(expert);
    }
    state = List.unmodifiable(next);
    await _persist(state);
  }

  Future<void> remove(String id) async {
    final next = state.where((e) => e.id != id).toList(growable: false);
    state = List.unmodifiable(next);
    await _persist(state);
  }
}

final customExpertsProvider = NotifierProvider<CustomExpertsController, List<ExpertProfile>>(
  CustomExpertsController.new,
);

/// Opens the expert picker and loads the chosen expert into the composer.
Future<void> showExpertPicker(BuildContext context, WidgetRef ref, {required String? sessionId}) async {
  final picked = await showAppSheet<ExpertProfile>(
    context,
    isScrollControlled: true,
    builder: (_) => const _ExpertPickerSheet(),
  );
  if (picked == null || !context.mounted) return;
  final language = Localizations.localeOf(context).languageCode;
  insertIntoComposer(context, ref, picked.reference(language), sessionId: sessionId);
  ScaffoldMessenger.maybeOf(context)?.showSnackBar(
    SnackBar(content: Text(context.l10n.expertLoaded(picked.name(language))), duration: const Duration(seconds: 2)),
  );
}

class _ExpertPickerSheet extends ConsumerStatefulWidget {
  const _ExpertPickerSheet();

  @override
  ConsumerState<_ExpertPickerSheet> createState() => _ExpertPickerSheetState();
}

class _ExpertPickerSheetState extends ConsumerState<_ExpertPickerSheet> {
  final _search = TextEditingController();
  ExpertField? _field;
  String _query = '';
  bool _mine = false;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _openEditor({ExpertProfile? existing}) async {
    final saved = await Navigator.of(context).push<ExpertProfile>(
      MaterialPageRoute<ExpertProfile>(builder: (_) => ExpertEditorPage(existing: existing)),
    );
    if (saved == null || !mounted) return;
    await ref.read(customExpertsProvider.notifier).save(saved);
    if (!mounted) return;
    final language = Localizations.localeOf(context).languageCode;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(context.l10n.expertSaved(saved.name(language))), duration: const Duration(seconds: 2)),
    );
  }

  Future<void> _delete(ExpertProfile expert) async {
    final l10n = context.l10n;
    final language = Localizations.localeOf(context).languageCode;
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(l10n.expertDeleteTitle(expert.name(language))),
        content: Text(l10n.expertDeleteHint),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(l10n.commonCancel)),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: Text(l10n.commonDelete)),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await ref.read(customExpertsProvider.notifier).remove(expert.id);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final language = Localizations.localeOf(context).languageCode;
    final custom = ref.watch(customExpertsProvider);
    final q = _query.trim().toLowerCase();
    final source = _mine ? custom : expertProfiles;
    final items = source.where((expert) {
      if (_field != null && expert.field != _field) return false;
      if (q.isEmpty) return true;
      return [
        expert.nameZh,
        expert.nameEn,
        expert.briefZh,
        expert.briefEn,
        expert.roleZh,
        expert.roleEn,
      ].any((text) => text.toLowerCase().contains(q));
    }).toList(growable: false);
    final fields = <ExpertField?>[null, ...ExpertField.values];
    return SafeArea(
      top: false,
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.74,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetHeader(
              l10n.expertTitle,
              actions: [
                TextButton.icon(
                  onPressed: () => unawaited(_openEditor()),
                  icon: const Icon(Icons.add_rounded, size: 18),
                  label: Text(l10n.expertNew),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    foregroundColor: colors.primary,
                    textStyle: theme.textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(kSheetGutter, 0, kSheetGutter, 10),
              child: Text(
                l10n.expertPickHint,
                style: theme.textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: kSheetGutter),
              child: _ExpertTabs(
                mine: _mine,
                onChanged: (mine) {
                  if (_mine == mine) return;
                  setState(() => _mine = mine);
                },
              ),
            ),
            const SizedBox(height: 10),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: kSheetGutter),
              child: TextField(
                controller: _search,
                onChanged: (value) => setState(() => _query = value),
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  hintText: l10n.expertSearchHint,
                  prefixIcon: Icon(AppIcons.search, size: 18, color: dsh.textTertiary),
                  isDense: true,
                  filled: true,
                  fillColor: colors.onSurface.withValues(alpha: 0.05),
                  contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 10),
            SizedBox(
              height: 36,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: kSheetGutter),
                child: Row(
                  children: [
                    for (final (index, field) in fields.indexed) ...[
                      if (index > 0) const SizedBox(width: 8),
                      ChoiceChip(
                        label: Text(expertFieldLabel(context, field)),
                        selected: _field == field,
                        showCheckmark: false,
                        onSelected: (_) => setState(() => _field = field),
                        visualDensity: VisualDensity.compact,
                        shape: const StadiumBorder(),
                        side: BorderSide(
                          color: _field == field ? colors.primary : colors.outlineVariant.withValues(alpha: 0.7),
                        ),
                        selectedColor: colors.primary.withValues(alpha: 0.14),
                        labelStyle: theme.textTheme.labelMedium?.copyWith(
                          color: _field == field ? colors.primary : colors.onSurfaceVariant,
                          fontWeight: _field == field ? FontWeight.w600 : FontWeight.w500,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 6),
            Expanded(
              child: items.isEmpty
                  ? (_mine && q.isEmpty && _field == null
                        ? _MineEmpty(onCreate: () => unawaited(_openEditor()))
                        : Center(
                            child: Text(
                              _mine ? l10n.expertMineEmpty : l10n.expertEmpty,
                              style: theme.textTheme.bodyMedium?.copyWith(color: dsh.textTertiary),
                            ),
                          ))
                  : ListView.separated(
                      padding: const EdgeInsets.fromLTRB(kSheetGutter, 4, kSheetGutter, 8),
                      itemCount: items.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 8),
                      itemBuilder: (context, index) {
                        final expert = items[index];
                        return _ExpertCard(
                          expert: expert,
                          language: language,
                          onTap: () => Navigator.of(context).pop(expert),
                          onEdit: expert.custom ? () => unawaited(_openEditor(existing: expert)) : null,
                          onDelete: expert.custom ? () => unawaited(_delete(expert)) : null,
                        );
                      },
                    ),
            ),
            SizedBox(height: MediaQuery.paddingOf(context).bottom + 8),
          ],
        ),
      ),
    );
  }
}

class _ExpertTabs extends StatelessWidget {
  const _ExpertTabs({required this.mine, required this.onChanged});

  final bool mine;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colors = Theme.of(context).colorScheme;
    return Container(
      height: 40,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: colors.onSurface.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Expanded(child: _TabButton(label: l10n.expertTitle, selected: !mine, onTap: () => onChanged(false))),
          Expanded(child: _TabButton(label: l10n.expertTabMine, selected: mine, onTap: () => onChanged(true))),
        ],
      ),
    );
  }
}

class _TabButton extends StatelessWidget {
  const _TabButton({required this.label, required this.selected, required this.onTap});

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: AnimatedContainer(
          duration: AppMotion.of(context, AppMotion.quick),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected ? colors.surface : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Text(
            label,
            style: theme.textTheme.labelLarge?.copyWith(
              color: selected ? colors.primary : colors.onSurfaceVariant,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            ),
          ),
        ),
      ),
    );
  }
}

class _MineEmpty extends StatelessWidget {
  const _MineEmpty({required this.onCreate});

  final VoidCallback onCreate;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(AppIcons.botRole, size: 36, color: dsh.textTertiary),
            const SizedBox(height: 12),
            Text(l10n.expertMineEmpty, style: theme.textTheme.titleMedium),
            const SizedBox(height: 6),
            Text(
              l10n.expertMineEmptyHint,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant, height: 1.5),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: onCreate,
              icon: const Icon(Icons.add_rounded, size: 18),
              label: Text(l10n.expertNew),
            ),
          ],
        ),
      ),
    );
  }
}

class _ExpertCard extends StatelessWidget {
  const _ExpertCard({
    required this.expert,
    required this.language,
    required this.onTap,
    this.onEdit,
    this.onDelete,
  });

  final ExpertProfile expert;
  final String language;
  final VoidCallback onTap;
  final VoidCallback? onEdit;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final l10n = context.l10n;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Ink(
          decoration: BoxDecoration(
            color: colors.onSurface.withValues(alpha: 0.04),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: colors.outlineVariant.withValues(alpha: 0.55)),
          ),
          padding: const EdgeInsets.fromLTRB(12, 12, 8, 12),
          child: Row(
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: colors.primary.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(expert.icon, size: 20, color: colors.primary),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            expert.name(language),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          expertFieldLabel(context, expert.field),
                          style: theme.textTheme.labelSmall?.copyWith(color: dsh.textTertiary),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      expert.brief(language),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant, height: 1.4),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 4),
              if (onEdit != null || onDelete != null)
                PopupMenuButton<String>(
                  padding: EdgeInsets.zero,
                  icon: Icon(Icons.more_vert_rounded, size: 20, color: dsh.textTertiary),
                  onSelected: (value) {
                    if (value == 'edit') onEdit?.call();
                    if (value == 'delete') onDelete?.call();
                  },
                  itemBuilder: (context) => [
                    if (onEdit != null)
                      PopupMenuItem(
                        value: 'edit',
                        child: Row(
                          children: [
                            const Icon(AppIcons.edit, size: 16),
                            const SizedBox(width: 8),
                            Text(l10n.commonEdit),
                          ],
                        ),
                      ),
                    if (onDelete != null)
                      PopupMenuItem(
                        value: 'delete',
                        child: Row(
                          children: [
                            Icon(Icons.delete_outline_rounded, size: 16, color: dsh.danger),
                            const SizedBox(width: 8),
                            Text(l10n.commonDelete),
                          ],
                        ),
                      ),
                  ],
                )
              else
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: Icon(Icons.chevron_right_rounded, size: 20, color: dsh.textTertiary),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Create or edit a custom expert. Pops with the saved [ExpertProfile].
class ExpertEditorPage extends ConsumerStatefulWidget {
  const ExpertEditorPage({super.key, this.existing});

  final ExpertProfile? existing;

  @override
  ConsumerState<ExpertEditorPage> createState() => _ExpertEditorPageState();
}

class _ExpertEditorPageState extends ConsumerState<ExpertEditorPage> {
  late final TextEditingController _name;
  late final TextEditingController _brief;
  late final TextEditingController _role;
  late ExpertField _field;
  late String _iconKey;

  @override
  void initState() {
    super.initState();
    final existing = widget.existing;
    _name = TextEditingController(text: existing?.nameZh ?? '');
    _brief = TextEditingController(text: existing?.briefZh ?? '');
    _role = TextEditingController(text: existing?.roleZh ?? '');
    _field = existing?.field ?? ExpertField.writing;
    _iconKey = existing?.iconKey ?? 'write';
    if (!expertIconChoices.containsKey(_iconKey)) _iconKey = 'write';
  }

  @override
  void dispose() {
    _name.dispose();
    _brief.dispose();
    _role.dispose();
    super.dispose();
  }

  void _toast(String message) {
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message), duration: const Duration(seconds: 2)));
  }

  void _save() {
    final l10n = context.l10n;
    final name = _name.text.trim();
    final brief = _brief.text.trim();
    final role = _role.text.trim();
    if (name.isEmpty) {
      _toast(l10n.expertFormNameRequired);
      return;
    }
    if (role.isEmpty) {
      _toast(l10n.expertFormRoleRequired);
      return;
    }
    final existing = widget.existing;
    Navigator.of(context).pop(
      ExpertProfile(
        id: existing?.id ?? 'custom-${DateTime.now().microsecondsSinceEpoch}',
        field: _field,
        iconKey: _iconKey,
        nameZh: name,
        nameEn: name,
        briefZh: brief,
        briefEn: brief,
        roleZh: role,
        roleEn: role,
        custom: true,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return AppPage.list(
      title: widget.existing == null ? l10n.expertFormNew : l10n.expertFormEdit,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _FormLabel(l10n.expertFormIcon),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final entry in expertIconChoices.entries)
                    Semantics(
                      button: true,
                      selected: _iconKey == entry.key,
                      label: entry.key,
                      child: InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: () => setState(() => _iconKey = entry.key),
                        child: AnimatedContainer(
                          duration: AppMotion.of(context, AppMotion.quick),
                          width: 44,
                          height: 44,
                          decoration: BoxDecoration(
                            color: _iconKey == entry.key
                                ? colors.primary.withValues(alpha: 0.14)
                                : colors.onSurface.withValues(alpha: 0.04),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: _iconKey == entry.key
                                  ? colors.primary
                                  : colors.outlineVariant.withValues(alpha: 0.6),
                              width: _iconKey == entry.key ? 1.6 : 1,
                            ),
                          ),
                          child: Icon(
                            entry.value,
                            size: 20,
                            color: _iconKey == entry.key ? colors.primary : colors.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 18),
              TextField(
                controller: _name,
                maxLength: 24,
                textInputAction: TextInputAction.next,
                decoration: InputDecoration(
                  labelText: l10n.expertFormName,
                  hintText: l10n.expertFormNameHint,
                  counterText: '',
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _brief,
                maxLength: 60,
                textInputAction: TextInputAction.next,
                decoration: InputDecoration(
                  labelText: l10n.expertFormBrief,
                  hintText: l10n.expertFormBriefHint,
                  counterText: '',
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 18),
              _FormLabel(l10n.expertFormField),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final field in ExpertField.values)
                    ChoiceChip(
                      label: Text(expertFieldLabel(context, field)),
                      selected: _field == field,
                      showCheckmark: false,
                      shape: const StadiumBorder(),
                      onSelected: (_) => setState(() => _field = field),
                      side: BorderSide(
                        color: _field == field ? colors.primary : colors.outlineVariant.withValues(alpha: 0.7),
                      ),
                      selectedColor: colors.primary.withValues(alpha: 0.14),
                      labelStyle: theme.textTheme.labelMedium?.copyWith(
                        color: _field == field ? colors.primary : colors.onSurfaceVariant,
                        fontWeight: _field == field ? FontWeight.w600 : FontWeight.w500,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 18),
              TextField(
                controller: _role,
                minLines: 6,
                maxLines: 12,
                maxLength: 2000,
                textAlignVertical: TextAlignVertical.top,
                decoration: InputDecoration(
                  labelText: l10n.expertFormRole,
                  hintText: l10n.expertFormRoleHint,
                  alignLabelWithHint: true,
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              FilledButton.icon(
                onPressed: _save,
                icon: const Icon(Icons.check_rounded, size: 18),
                label: Text(l10n.expertFormSave),
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(46)),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _FormLabel extends StatelessWidget {
  const _FormLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Text(
    text,
    style: Theme.of(context).textTheme.labelLarge?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
  );
}
