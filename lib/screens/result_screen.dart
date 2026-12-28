import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/theme.dart';
import '../data/db.dart';
import '../data/models.dart';
import '../data/settings.dart';
import '../l10n/strings.dart';
import '../services/food_db.dart';
import '../services/online_analyzer.dart';
import '../services/nutrition_db.dart';
import '../services/portion_learner.dart';
import '../widgets/common.dart';
import 'manual_add_screen.dart';

/// Result + confirmation screen (v1.0.11): every item can be confirmed or
/// corrected (grams, cooking style, oil), hidden calories can be added, and
/// the total is shown as a range with a confidence level.
class ResultScreen extends StatefulWidget {
  final AnalysisResult result;
  final DiaryEntry? editing; // when editing an existing diary entry
  const ResultScreen({super.key, required this.result, this.editing});

  @override
  State<ResultScreen> createState() => _ResultScreenState();
}

/// "Hidden calories": things a photo usually does not show.
class _Hidden {
  final String key, foodId;
  final String unit; // household unit used for one step
  const _Hidden(this.key, this.foodId, this.unit);
}

const _hidden = [
  _Hidden('hidden_bread', 'ekmek_dilim', 'slice'),
  _Hidden('hidden_sugar', 'sugar_cube', 'piece'),
  _Hidden('hidden_oil', 'olive_oil', 'tbsp'),
  _Hidden('hidden_sauce', 'salad_dressing', 'tbsp'),
];

void _setFoodCooking(FoodItem item, String cooking) {
  item.cookBase ??= FoodItem.guessCook('${item.nameEn ?? ''} ${item.name}');
  item.cook = cooking;
}

class _ResultScreenState extends State<ResultScreen> {
  late List<FoodItem> items;
  late MealType meal;
  late AnalysisSource source;
  String? imagePath;
  bool _saving = false;
  bool _reanalyzing = false;
  bool _clarified = false;
  final Map<String, int> _extra = {};

  bool get _analysed =>
      source == AnalysisSource.ai || source == AnalysisSource.offline;
  bool get _photo => _analysed && imagePath != null;

  @override
  void initState() {
    super.initState();
    items = widget.result.items
        .map((i) => FoodItem.fromJson(i.toJson()))
        .toList();
    source = widget.result.source;
    imagePath = widget.result.imagePath;
    meal = widget.editing?.meal ?? _guessMeal();
  }

  static MealType _guessMeal() {
    final h = DateTime.now().hour;
    if (h < 11) return MealType.breakfast;
    if (h < 15) return MealType.lunch;
    if (h < 18) return MealType.snack;
    return MealType.dinner;
  }

  /// Hidden-calorie lines as food items.
  List<FoodItem> _extraItems(String lang) {
    final out = <FoodItem>[];
    for (final h in _hidden) {
      final n = _extra[h.key] ?? 0;
      if (n <= 0) continue;
      final f = FoodDb.instance.byId(h.foodId);
      if (f == null) continue;
      out.add(FoodItem.fromFood(f, lang,
          grams: n * FoodDb.unitGrams(f, h.unit))
        ..confirmed = true
        ..dataSource = 'user');
    }
    return out;
  }

  List<FoodItem> get _all => [...items.where((item) => item.missingPhotoInfo == null), ..._extraItems(Settings.instance.lang)];
  double get total => _all.fold(0, (s, i) => s + i.kcal);
  double get totalMin => _all.fold(0, (s, i) => s + i.kcalMin);
  double get totalMax => _all.fold(0, (s, i) => s + i.kcalMax);

  /// Calorie-weighted confidence of the meal (confirmed items count as 1).
  double get confidence {
    final all = _all;
    final t = all.fold(0.0, (s, i) => s + i.kcal);
    if (t <= 0) return all.isEmpty ? 0 : 1;
    return all.fold(
            0.0, (s, i) => s + (i.confirmed ? 1.0 : i.confidence) * i.kcal) /
        t;
  }

  Future<String?> _persistImage() async {
    if (imagePath == null) return null;
    final src = File(imagePath!);
    if (!await src.exists()) return null;
    final dir = await getApplicationDocumentsDirectory();
    final imgDir = Directory(p.join(dir.path, 'photos'));
    await imgDir.create(recursive: true);
    if (p.isWithin(imgDir.path, src.path)) return src.path;
    final dst = File(p.join(
        imgDir.path, '${DateTime.now().millisecondsSinceEpoch}.jpg'));
    // store a downscaled copy to save space
    final bytes = await OnlineAnalyzer.prepareImage(src);
    await dst.writeAsBytes(bytes);
    return dst.path;
  }

  Future<void> _save() async {
    final s = S.of(context);
    final all = _all;
    if (all.isEmpty) return;
    setState(() => _saving = true);
    if (_analysed && widget.editing == null) {
      await PortionLearner.instance.record(
          _photo ? items.where((item) => item.confirmed).toList() : items);
    }
    final path = await _persistImage();
    final e = DiaryEntry(
      id: widget.editing?.id,
      time: widget.editing?.time ?? DateTime.now(),
      meal: meal,
      items: [...all, ...items.where((item) => item.missingPhotoInfo != null)],
      source: source,
      imagePath: path,
      note: widget.result.note,
    );
    if (widget.editing == null) {
      await AppDb.instance.insertEntry(e);
    } else {
      await AppDb.instance.updateEntry(e);
    }
    if (!mounted) return;
    showSnack(context, s['added']);
    Navigator.pop(context, true);
  }

  /// 1.1.1: bu öğünü favorilere kaydet (adı sorulur).
  Future<void> _saveFav() async {
    final s = S.of(context);
    final c = TextEditingController(text: _all.map((e) => e.name).take(3).join(', '));
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s['sv_add_fav']),
        content: TextField(
            controller: c,
            autofocus: true,
            decoration: InputDecoration(labelText: s['name'])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(s['cancel'])),
          FilledButton(onPressed: () => Navigator.pop(ctx, c.text.trim()), child: Text(s['save'])),
        ],
      ),
    );
    if (name == null || name.isEmpty) return;
    await AppDb.instance.saveSaved(SavedMeal(
        kind: 'fav',
        name: name,
        items: _all.map((i) => FoodItem.fromJson(i.toJson())..confirmed = true).toList()));
    if (mounted) showSnack(context, s['sv_fav_saved']);
  }

  Future<void> _reanalyze() async {
    if (imagePath == null) return;
    setState(() => _reanalyzing = true);
    try {
      final r = await OnlineAnalyzer.analyze(
          File(imagePath!), Settings.instance.lang);
      if (r != null && mounted) {
        PortionLearner.instance.apply(r.items,
            userListed: (widget.result.hint ?? '').isNotEmpty);
        setState(() {
          items = r.items;
          source = r.source;
          _clarified = false;
        });
      }
    } catch (e) {
      if (mounted) {
        final err = OnlineAnalyzer.toAiError(e, '-');
        showSnack(context, '${S.of(context)[err.key]}\n(${err.detail})');
      }
    } finally {
      if (mounted) setState(() => _reanalyzing = false);
    }
  }

  Future<void> _addItem({PhotoPosition? position}) async {
    final item = await Navigator.push<FoodItem>(
      context,
      MaterialPageRoute(builder: (_) => ManualAddScreen(pickOnly: true)),
    );
    if (item != null && mounted) {
      setState(() => items.add(item
        ..confirmed = true
        ..photoPosition = position));
    }
  }

  Future<void> _replaceFood(FoodItem previous, {bool clarify = false}) async {
    final replacement = await Navigator.push<FoodItem>(
      context,
      MaterialPageRoute(builder: (_) => ManualAddScreen(pickOnly: true)),
    );
    if (!mounted || replacement == null) return;
    final index = items.indexOf(previous);
    if (index < 0) return;
    setState(() {
      items[index] = replacement
        ..confirmed = true
        ..photoPosition = previous.photoPosition;
      if (clarify) _clarified = true;
    });
  }

  Future<void> _enterGrams(FoodItem item) async {
    final s = S.of(context);
    final grams = await showDialog<double>(
      context: context,
      builder: (ctx) {
        final form = GlobalKey<FormState>();
        double? amount;
        return AlertDialog(
          title: Text(s['photo_enter_grams']),
          content: Form(
            key: form,
            child: TextFormField(
              autofocus: true,
              initialValue: item.grams.toStringAsFixed(
                  item.grams == item.grams.roundToDouble() ? 0 : 1),
              decoration: InputDecoration(labelText: s['grams']),
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              validator: (value) {
                final digits = (value ?? '').trim().replaceAll(',', '.').replaceAll('٫', '.');
                final parsed = double.tryParse(String.fromCharCodes(digits.runes.map(
                    (r) => r >= 0x660 && r <= 0x669 ? r - 0x630 : r)));
                if (parsed == null || !parsed.isFinite || parsed < 1 || parsed > 1500) {
                  return s['photo_grams_error'];
                }
                amount = parsed;
                return null;
              },
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(s['cancel']),
            ),
            FilledButton(
              onPressed: () {
                if (form.currentState!.validate()) Navigator.pop(ctx, amount);
              },
              child: Text(s['ok']),
            ),
          ],
        );
      },
    );
    if (!mounted || grams == null || !items.contains(item)) return;
    final answersQuestion = identical(_photoTarget, item) &&
        (item.clarification ?? (item.identityUncertain ? 'identity' : 'portion')) ==
            'portion';
    setState(() {
      item
        ..missingPhotoInfo = null
        ..grams = grams
        ..confirmed = true;
      if (answersQuestion) _clarified = true;
    });
  }

  FoodItem? get _photoTarget {
    if (!_photo || _clarified) return null;
    FoodItem? target;
    var importance = -1.0;
    for (final item in items) {
      if (item.missingPhotoInfo != null && item.missingPhotoInfo != 'identity') continue;
      if (item.confirmed && !item.identityUncertain &&
          item.clarification != 'cooking' && item.clarification != 'oil') {
        continue;
      }
      final span = item.kcalMax - item.kcalMin;
      final score = item.clarification == null ? span : span + item.kcal;
      if (score > importance) {
        target = item;
        importance = score;
      }
    }
    return target;
  }

  void _acceptName(FoodItem item) {
    setState(() {
      if (item.missingPhotoInfo == 'identity') {
        item
          ..missingPhotoInfo = null
          ..grams = item.predGrams!;
      }
      item
        ..identityUncertain = false
        ..clarification = null
        ..alternativeName = null;
      _clarified = true;
    });
  }

  void _chooseAlternative(FoodItem item) {
    final name = item.alternativeName!;
    final match = FoodDb.instance.scoredMatch(name);
    final valid = match != null && match.$2 >= 67 && match.$1.id != item.foodId;
    final replacement = valid
        ? FoodItem.fromFood(match.$1, Settings.instance.lang, grams: item.grams)
        : FoodItem(name: name, grams: 0, kcalPer100: 0, missingPhotoInfo: 'food');
    if (!valid && item.alternativeUsda != null) {
      final row = NutritionDb.instance.matchUsda(item.alternativeUsda!);
      if (row != null && row.desc != item.nameEn) {
        replacement
          ..kcalPer100 = row.kcal
          ..proteinPer100 = row.protein
          ..carbsPer100 = row.carbs
          ..fatPer100 = row.fat
          ..dataSource = 'usda'
          ..nameEn = row.desc
          ..grams = item.grams
          ..missingPhotoInfo = null;
      }
    }
    if (replacement.missingPhotoInfo == null) {
      replacement
        ..gramsMin = item.minGrams
        ..gramsMax = item.maxGrams
        ..predGrams = item.grams
        ..confirmed = item.confirmed
        ..typicalPortion = item.typicalPortion;
    }
    setState(() {
      items[items.indexOf(item)] = replacement..photoPosition = item.photoPosition;
      _clarified = true;
    });
  }

  Future<void> _editPhotoItem(FoodItem item) async {
    final s = S.of(context);
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(title: Text(item.name)),
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: Text(s['photo_change_food']),
              onTap: () => Navigator.pop(context, 'food'),
            ),
            if (item.missingPhotoInfo != 'food' &&
                item.missingPhotoInfo != 'identity')
              ListTile(
                leading: const Icon(Icons.scale_outlined),
                title: Text(s['photo_enter_grams']),
                onTap: () => Navigator.pop(context, 'grams'),
              ),
          ],
        ),
      ),
    );
    if (!mounted || !items.contains(item)) return;
    if (action == 'food') {
      await _replaceFood(item, clarify: identical(_photoTarget, item));
    } else if (action == 'grams') {
      await _enterGrams(item);
    }
  }

  Widget _platePhoto(File file, S s) {
    final markers = items.where((item) => item.photoPosition != null);
    return Column(
      children: [
        Center(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(24),
            child: Stack(
              children: [
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 340),
                  child: Image.file(file, fit: BoxFit.contain),
                ),
                Positioned.fill(
                  child: LayoutBuilder(
                    builder: (context, size) => GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTapUp: (details) => _addItem(
                        position: PhotoPosition(
                          details.localPosition.dx / size.maxWidth,
                          details.localPosition.dy / size.maxHeight,
                        ),
                      ),
                      child: Stack(
                        children: [
                          for (final (index, item) in markers.indexed)
                            Align(
                              alignment: Alignment(
                                item.photoPosition!.x * 2 - 1,
                                item.photoPosition!.y * 2 - 1,
                              ),
                              child: IconButton.filled(
                                tooltip: item.name,
                                onPressed: () => _editPhotoItem(item),
                                icon: Text(
                                  '${index + 1}',
                                  style: TextStyle(
                                    color: Theme.of(context).colorScheme.onPrimary,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        Text(s['photo_edit_hint'], textAlign: TextAlign.center),
      ],
    );
  }

  Widget _photoQuestion(S s, FoodItem item) {
    final kind = item.clarification ??
        (item.identityUncertain ? 'identity' : 'portion');
    final food = item.foodId == null ? null : FoodDb.instance.byId(item.foodId!);
    final bowl = food == null ? null :
        FoodDb.defaultUnits(food)['bowl'] ?? food.units['cup'];
    final suggestedPortion = item.confirmed ? item.grams : item.predGrams ?? item.grams;
    final actions = switch (kind) {
      'identity' => <Widget>[
          OutlinedButton(
            onPressed: () => _acceptName(item),
            child: Text(item.alternativeName == null ? s['photo_name_right'] : item.name),
          ),
          if (item.alternativeName != null)
            OutlinedButton(onPressed: () => _chooseAlternative(item), child: Text(item.alternativeName!)),
          OutlinedButton(
            onPressed: () => _replaceFood(item, clarify: true),
            child: Text(s['photo_change_food']),
          ),
        ],
      'cooking' => [
          for (final cooking in FoodItem.cookOil.keys)
            OutlinedButton(
              onPressed: () => setState(() {
                _setFoodCooking(item, cooking);
                item.clarification = null;
                _clarified = true;
              }),
              child: Text(s['cook_$cooking']),
            ),
        ],
      'oil' => [
          for (final level in FoodItem.oilLevel.keys)
            OutlinedButton(
              onPressed: () => setState(() {
                item
                  ..oil = level
                  ..clarification = null;
                _clarified = true;
              }),
              child: Text(s['oil_$level']),
            ),
        ],
      _ => [
          for (final (label, multiplier) in
              (bowl == null ? [('small', 0.6), ('medium', 1.0), ('large', 1.5)] : [('half_bowl', 0.5), ('one_bowl', 1.0)]))
            OutlinedButton(
              onPressed: () => setState(() {
                item.grams = ((bowl ?? suggestedPortion) * multiplier).clamp(5, 1500).roundToDouble();
                item.clarification = null;
                _clarified = true;
              }),
              child: Text(s[label]),
            ),
          OutlinedButton(
            onPressed: () => _enterGrams(item),
            child: Text(s['photo_enter_grams']),
          ),
        ],
    };
    return SoftCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(s['photo_ask_$kind'].replaceAll('{food}', item.name),
              style: Theme.of(context).textTheme.titleMedium),
          if (kind == 'identity' && item.alternativeName != null)
            Text(s['photo_alternative'].replaceAll('{food}', item.alternativeName!)),
          Wrap(spacing: 8, runSpacing: 4, children: actions),
          TextButton(
            onPressed: () => setState(() => _clarified = true),
            child: Text(s[item.missingPhotoInfo == 'identity' ? 'photo_skip_identity' : 'photo_unsure_keep']),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final img = imagePath == null ? null : File(imagePath!);
    final sourceLabel = switch (source) {
      AnalysisSource.ai => s['source_ai'],
      AnalysisSource.offline => s['source_offline'],
      AnalysisSource.barcode => s['source_barcode'],
      AnalysisSource.manual => s['source_manual'],
    };
    final conf = confidence;
    final lo = totalMin.round(), hi = totalMax.round();
    final showRange = _analysed && hi > lo && (_photo || hi - lo >= 10);
    final unsure = items
        .where((i) =>
            !i.confirmed && (i.question != null || i.confidence < 0.6))
        .toList();
    final excluded = items.where((item) => item.missingPhotoInfo != null).toList();
    final photoTarget = _photoTarget;
    return Scaffold(
      appBar: AppBar(title: Text(s['result']), actions: [
        IconButton(
          tooltip: s['sv_add_fav'],
          onPressed: _all.isEmpty ? null : _saveFav,
          icon: const Icon(Icons.star_border_rounded),
        ),
      ]),
      body: ListView(
        padding: EdgeInsets.fromLTRB(20, 0, 20, 120),
        children: [
          if (img != null && img.existsSync())
            _photo
                ? _platePhoto(img, s)
                : ClipRRect(
                    borderRadius: BorderRadius.circular(24),
                    child: Image.file(img, height: 220, fit: BoxFit.cover),
                  ),
          SizedBox(height: 16),
          if (!_photo || _all.isNotEmpty) GradientCard(
            child: Column(
              children: [
                Text(s[_photo && excluded.isNotEmpty ? 'photo_partial' : _photo ? 'photo_estimated_total' : 'total_calories'],
                    style: TextStyle(
                        color: Colors.white70, fontWeight: FontWeight.w600)),
                Text('${total.round()}',
                    style: TextStyle(
                        color: Colors.white,
                        fontSize: 44,
                        fontWeight: FontWeight.w800)),
                Text(s['kcal'],
                    style: TextStyle(color: Colors.white70)),
                if (_photo)
                  Text(s['photo_included'].replaceAll('{foods}', _all.map((i) => i.name).join(', ')),
                      textAlign: TextAlign.center, style: const TextStyle(color: Colors.white)),
                if (showRange) ...[
                  SizedBox(height: 4),
                  Text('${s['range_label']}: $lo – $hi ${s['kcal']}',
                      style: TextStyle(
                          color: Colors.white, fontWeight: FontWeight.w600)),
                ],
                SizedBox(height: 12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    _macro(
                        s['protein'], _all.fold(0.0, (a, i) => a + i.protein)),
                    _macro(s['carbs'], _all.fold(0.0, (a, i) => a + i.carbs)),
                    _macro(s['fat'], _all.fold(0.0, (a, i) => a + i.fat)),
                  ],
                ),
                if (_analysed && !_photo) ...[
                  SizedBox(height: 12),
                  _ConfidenceBar(value: conf, label: s['conf_label']),
                ],
                SizedBox(height: 10),
                Container(
                  padding:
                      EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.2),
                      borderRadius: BorderRadius.circular(10)),
                  child: Text(sourceLabel,
                      style:
                          TextStyle(color: Colors.white, fontSize: 12)),
                ),
              ],
            ),
          ),
          if (source == AnalysisSource.offline && imagePath != null) ...[
            SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: _reanalyzing ? null : _reanalyze,
              icon: _reanalyzing
                  ? SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : Icon(Icons.cloud_sync_rounded),
              label: Text(s['reanalyze_online']),
            ),
          ],
          for (final item in excluded)
            ListTile(
              title: Text(item.name),
              subtitle: Text(s[item.missingPhotoInfo == 'identity' ? 'photo_missing_identity' : item.missingPhotoInfo == 'portion' ? 'photo_missing_portion' : 'photo_missing_food']),
              trailing: TextButton(
                onPressed: () => item.missingPhotoInfo == 'portion' ? _enterGrams(item) : _replaceFood(item),
                child: Text(s[item.missingPhotoInfo == 'portion' ? 'photo_enter_grams' : 'photo_change_food']),
              ),
            ),
          if (photoTarget != null) ...[
            SizedBox(height: 14),
            _photoQuestion(s, photoTarget),
          ],
          if (_analysed && !_photo && unsure.isNotEmpty) ...[
            SizedBox(height: 14),
            SoftCard(
              color: AppColors.peach.withValues(alpha: 0.18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(children: [
                    Icon(Icons.help_outline_rounded,
                        color: AppColors.carbs),
                    SizedBox(width: 8),
                    Expanded(
                      child: Text(s['check_title'],
                          style: TextStyle(
                              fontWeight: FontWeight.w700, fontSize: 16)),
                    ),
                  ]),
                  SizedBox(height: 4),
                  Text(s['check_sub'],
                      style: Theme.of(context).textTheme.bodySmall),
                  SizedBox(height: 6),
                  for (final u in unsure)
                    Padding(
                      padding: EdgeInsets.only(top: 4),
                      child: Text(
                          '• ${u.name}: ${u.question ?? s['ask_portion']}'),
                    ),
                ],
              ),
            ),
          ],
          SizedBox(height: 20),
          Row(
            children: [
              Text(s['items_found'],
                  style: Theme.of(context).textTheme.titleLarge),
              Spacer(),
              IconButton(
                  onPressed: _addItem,
                  icon: Icon(Icons.add_circle_rounded,
                      color: AppColors.rose, size: 28)),
            ],
          ),
          if (items.isEmpty)
            SoftCard(child: Text(s[_photo ? 'photo_no_match' : 'not_food'])),
          if (_photo && source == AnalysisSource.offline && items.isNotEmpty)
            Text(s['photo_offline_note'], style: Theme.of(context).textTheme.bodySmall),
          ...items.asMap().entries.where((e) => e.value.missingPhotoInfo == null).map((e) => _ItemCard(
                key: ObjectKey(e.value),
                item: e.value,
                detailed: _analysed,
                photo: _photo,
                onAlternative: () => _chooseAlternative(e.value),
                onChangeFood: () => _replaceFood(e.value,
                    clarify: identical(photoTarget, e.value)),
                onEnterGrams: () => _enterGrams(e.value),
                onChanged: () => setState(() {}),
                onDelete: () => setState(() => items.removeAt(e.key)),
              )),
          if (_analysed) ...[
            SizedBox(height: 8),
            _hiddenCard(s),
          ],
          SizedBox(height: 16),
          Text(s['meal'], style: Theme.of(context).textTheme.titleMedium),
          SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: MealType.values
                .map((m) => ChoiceChip(
                      label: Text(s[m.name]),
                      selected: meal == m,
                      selectedColor: AppColors.roseSoft,
                      onSelected: (_) => setState(() => meal = m),
                    ))
                .toList(),
          ),
          if (!_photo && widget.result.note != null &&
              widget.result.note!.isNotEmpty &&
              !['no_internet', 'online_failed', 'no_key']
                  .contains(widget.result.note)) ...[
            SizedBox(height: 16),
            SoftCard(
                color: AppColors.lavenderSoft.withValues(alpha: 0.4),
                child: Text(widget.result.note!)),
          ],
        ],
      ),
      bottomSheet: Container(
        padding: EdgeInsets.fromLTRB(20, 12, 20, 24),
        color: AppColors.cream,
        child: FilledButton.icon(
          onPressed: _saving || _all.isEmpty ? null : _save,
          icon: Icon(Icons.bookmark_added_rounded),
          label: Text(widget.editing == null ? s['add_to_diary'] : s['save']),
        ),
      ),
    );
  }

  Widget _hiddenCard(S s) {
    return SoftCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Icon(Icons.visibility_off_rounded, color: AppColors.lavender),
            SizedBox(width: 8),
            Text(s['hidden_title'],
                style:
                    TextStyle(fontWeight: FontWeight.w700, fontSize: 16)),
          ]),
          SizedBox(height: 2),
          Text(s['hidden_sub'], style: Theme.of(context).textTheme.bodySmall),
          SizedBox(height: 6),
          for (final h in _hidden)
            Builder(builder: (_) {
              final n = _extra[h.key] ?? 0;
              final f = FoodDb.instance.byId(h.foodId);
              final one = f == null
                  ? 0
                  : f.kcal * FoodDb.unitGrams(f, h.unit) / 100;
              return Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(s[h.key]),
                        Text(
                            '${one.round()} ${s['kcal']} × $n'
                            '${n > 0 ? ' = ${(one * n).round()} ${s['kcal']}' : ''}',
                            style: Theme.of(context).textTheme.bodySmall),
                      ],
                    ),
                  ),
                  IconButton(
                      onPressed: n > 0
                          ? () => setState(() => _extra[h.key] = n - 1)
                          : null,
                      icon: Icon(Icons.remove_circle_outline_rounded)),
                  Text('$n',
                      style: TextStyle(
                          fontWeight: FontWeight.w700, fontSize: 16)),
                  IconButton(
                      onPressed: n < 20
                          ? () => setState(() => _extra[h.key] = n + 1)
                          : null,
                      icon: Icon(Icons.add_circle_outline_rounded,
                          color: AppColors.rose)),
                ],
              );
            }),
        ],
      ),
    );
  }

  Widget _macro(String label, double g) => Column(children: [
        Text('${g.round()} g',
            style: TextStyle(
                color: Colors.white, fontWeight: FontWeight.w700)),
        Text(label,
            style: TextStyle(color: Colors.white70, fontSize: 12)),
      ]);
}

class _ConfidenceBar extends StatelessWidget {
  final double value;
  final String label;
  const _ConfidenceBar({required this.value, required this.label});

  @override
  Widget build(BuildContext context) {
    final v = value.clamp(0.0, 1.0).toDouble();
    final color = v >= 0.75
        ? AppColors.mint
        : v >= 0.55
            ? AppColors.peach
            : Colors.redAccent;
    return Row(
      children: [
        Text('$label ${(v * 100).round()}%',
            style: TextStyle(color: Colors.white, fontSize: 12)),
        SizedBox(width: 10),
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: LinearProgressIndicator(
              value: v,
              minHeight: 8,
              color: color,
              backgroundColor: Colors.white.withValues(alpha: 0.25),
            ),
          ),
        ),
      ],
    );
  }
}

class _ItemCard extends StatefulWidget {
  final FoodItem item;
  final bool detailed; // photo analysis: show cooking / oil / confirm
  final bool photo;
  final VoidCallback onChangeFood;
  final VoidCallback onEnterGrams;
  final VoidCallback onAlternative;
  final VoidCallback onChanged;
  final VoidCallback onDelete;
  const _ItemCard(
      {super.key,
      required this.item,
      required this.detailed,
      required this.photo,
      required this.onChangeFood,
      required this.onEnterGrams,
      required this.onAlternative,
      required this.onChanged,
      required this.onDelete});

  @override
  State<_ItemCard> createState() => _ItemCardState();
}

class _ItemCardState extends State<_ItemCard> {
  late final double base = widget.item.grams; // "medium" portion

  static const _cooks = ['raw', 'boiled', 'grilled', 'baked', 'stewed', 'fried'];

  void _changed() {
    widget.onChanged();
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final item = widget.item;
    final src = switch (item.dataSource) {
      'db' => s['src_db'],
      'usda' => s['src_usda'],
      'ai' => s['src_ai'],
      _ => null,
    };
    final lo = item.kcalMin.round(), hi = item.kcalMax.round();
    final small = Theme.of(context).textTheme.bodySmall;
    return Padding(
      padding: EdgeInsets.only(bottom: 10),
      child: SoftCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (widget.detailed && !widget.photo)
                  InkWell(
                    borderRadius: BorderRadius.circular(20),
                    onTap: () {
                      item.confirmed = !item.confirmed;
                      _changed();
                    },
                    child: Padding(
                      padding: EdgeInsetsDirectional.only(end: 6),
                      child: Icon(
                          item.confirmed
                              ? Icons.check_circle_rounded
                              : Icons.radio_button_unchecked_rounded,
                          color: item.confirmed
                              ? AppColors.mint
                              : AppColors.inkSoft),
                    ),
                  ),
                Expanded(
                  child: Text(item.name,
                      style: TextStyle(
                          fontWeight: FontWeight.w700, fontSize: 16)),
                ),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text('${item.kcal.round()} ${s['kcal']}',
                        style: TextStyle(
                            fontWeight: FontWeight.w800,
                            color: AppColors.rose)),
                    if (widget.detailed && hi - lo >= 5)
                      Text('$lo–$hi', style: small),
                  ],
                ),
                IconButton(
                    onPressed: widget.onDelete,
                    icon: Icon(Icons.delete_outline_rounded,
                        color: AppColors.inkSoft)),
              ],
            ),
            if (widget.detailed && !widget.photo && item.question != null && !item.confirmed)
              Container(
                margin: EdgeInsets.only(bottom: 6),
                padding:
                    EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                    color: AppColors.peach.withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(10)),
                child: Row(children: [
                  Icon(Icons.help_outline_rounded,
                      size: 16, color: AppColors.carbs),
                  SizedBox(width: 6),
                  Expanded(
                      child: Text(item.question!,
                          style: TextStyle(fontSize: 13))),
                ]),
              ),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('${s[widget.photo ? _portionLabel(item) : 'portion']} · '
                    '${item.grams.round()} ${s['grams']}',
                    style: small),
                if (src != null) _badge(src),
                if (!widget.photo && item.confidence < 1 && !item.confirmed)
                  Text('${s['confidence']}: ${(item.confidence * 100).round()}%',
                      style: small),
              ],
            ),
            if (widget.photo && !item.confirmed && item.maxGrams > item.minGrams)
              Text(
                s['photo_portion_range'].replaceAll('{range}',
                  '${item.minGrams.round()}–${item.maxGrams.round()} ${s['grams']}'),
                style: small,
              ),
            if (widget.photo && item.identityUncertain)
              Text(
                item.alternativeName == null
                    ? s['photo_identity_uncertain']
                    : s['photo_alternative'].replaceAll('{food}', item.alternativeName!),
                style: small,
              ),
            if (item.learned)
              Padding(
                padding: EdgeInsets.only(top: 2),
                child: Row(children: [
                  Icon(Icons.auto_graph_rounded,
                      size: 14, color: AppColors.lavender),
                  SizedBox(width: 4),
                  Expanded(child: Text(s['learned_note'], style: small)),
                ]),
              ),
            if (widget.photo)
              Wrap(spacing: 8, children: [
                if (item.alternativeName != null)
                  OutlinedButton(onPressed: widget.onAlternative, child: Text(item.alternativeName!)),
                TextButton(onPressed: widget.onChangeFood, child: Text(s['photo_change_food'])),
                TextButton(onPressed: widget.onEnterGrams, child: Text(s['photo_enter_grams'])),
              ]),
            if (!widget.photo) Slider(
              value: item.grams.clamp(5, 1500),
              min: 5,
              max: 1500,
              divisions: 299,
              activeColor: AppColors.rose,
              onChanged: (v) {
                item.grams = v.roundToDouble();
                _changed();
              },
            ),
            if (!widget.photo) Row(
              children: [
                _portionBtn(s['small'], 0.6),
                SizedBox(width: 6),
                _portionBtn(s['medium'], 1.0),
                SizedBox(width: 6),
                _portionBtn(s['large'], 1.5),
                Spacer(),
                MacroChip(
                    label: 'P', grams: item.protein, color: AppColors.protein),
                SizedBox(width: 4),
                MacroChip(
                    label: 'C', grams: item.carbs, color: AppColors.carbs),
                SizedBox(width: 4),
                MacroChip(label: 'F', grams: item.fat, color: AppColors.fat),
              ],
            ),
            if (widget.detailed) ...[
              SizedBox(height: 10),
              Text(s['cook_title'], style: small),
              SizedBox(height: 4),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(children: [
                  for (final c in _cooks)
                    Padding(
                      padding: EdgeInsetsDirectional.only(end: 6),
                      child: ChoiceChip(
                        label: Text(s['cook_$c']),
                        selected: (item.cook ?? item.cookBase) == c,
                        selectedColor: AppColors.roseSoft,
                        visualDensity: VisualDensity.compact,
                        onSelected: (_) {
                          _setFoodCooking(item, c);
                          _changed();
                        },
                      ),
                    ),
                ]),
              ),
              SizedBox(height: 6),
              Text(s['oil_title'], style: small),
              SizedBox(height: 4),
              Wrap(spacing: 6, children: [
                for (final o in ['none', 'normal', 'high'])
                  ChoiceChip(
                    label: Text(s['oil_$o']),
                    selected: item.oil == o,
                    selectedColor: AppColors.roseSoft,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) {
                      item.oil = o;
                      _changed();
                    },
                  ),
              ]),
            ],
          ],
        ),
      ),
    );
  }

  String _portionLabel(FoodItem item) {
    if (item.confirmed) return 'photo_portion_entered';
    return item.typicalPortion ? 'photo_portion_typical' : 'photo_portion_estimated';
  }

  Widget _badge(String text) => Container(
        padding: EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
            color: AppColors.lavenderSoft.withValues(alpha: 0.6),
            borderRadius: BorderRadius.circular(6)),
        child: Text(text, style: TextStyle(fontSize: 11)),
      );

  Widget _portionBtn(String label, double mult) => InkWell(
        onTap: () {
          widget.item.grams = (base * mult).roundToDouble().clamp(5, 1500);
          _changed();
        },
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
              color: AppColors.lavenderSoft.withValues(alpha: 0.5),
              borderRadius: BorderRadius.circular(10)),
          child: Text(label, style: TextStyle(fontSize: 11)),
        ),
      );
}
