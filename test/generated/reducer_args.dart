// GENERATED REDUCER ARGUMENT CLASSES AND DECODERS - DO NOT MODIFY BY HAND

import 'package:spacetimedb_sdk/codegen.dart';

import 'server_position.dart';

class AddOwnedItemArgs {
  AddOwnedItemArgs({required this.label});

  final String label;
}

class AddOwnedItemArgsDecoder implements ReducerArgDecoder<AddOwnedItemArgs> {
  const AddOwnedItemArgsDecoder();

  @override
  AddOwnedItemArgs decode(BsatnDecoder decoder) {
    final label = decoder.readString();
    return AddOwnedItemArgs(label: label);
  }
}

class AddScoreLineArgs {
  AddScoreLineArgs({required this.team, required this.points});

  final String team;

  final int points;
}

class AddScoreLineArgsDecoder implements ReducerArgDecoder<AddScoreLineArgs> {
  const AddScoreLineArgsDecoder();

  @override
  AddScoreLineArgs decode(BsatnDecoder decoder) {
    final team = decoder.readString();
    final points = decoder.readU32();
    return AddScoreLineArgs(team: team, points: points);
  }
}

class BulkInsertEntitiesArgs {
  BulkInsertEntitiesArgs({required this.count});

  final int count;
}

class BulkInsertEntitiesArgsDecoder
    implements ReducerArgDecoder<BulkInsertEntitiesArgs> {
  const BulkInsertEntitiesArgsDecoder();

  @override
  BulkInsertEntitiesArgs decode(BsatnDecoder decoder) {
    final count = decoder.readU32();
    return BulkInsertEntitiesArgs(count: count);
  }
}

class CreateCadenceItemArgs {
  CreateCadenceItemArgs({
    required this.id,
    required this.cadence,
    required this.label,
  });

  final int id;

  final ScheduleAt cadence;

  final String label;
}

class CreateCadenceItemArgsDecoder
    implements ReducerArgDecoder<CreateCadenceItemArgs> {
  const CreateCadenceItemArgsDecoder();

  @override
  CreateCadenceItemArgs decode(BsatnDecoder decoder) {
    final id = decoder.readU32();
    final cadence = ScheduleAt.decodeBsatn(decoder);
    final label = decoder.readString();
    return CreateCadenceItemArgs(id: id, cadence: cadence, label: label);
  }
}

class CreateFolderArgs {
  CreateFolderArgs({required this.path, required this.name});

  final String path;

  final String name;
}

class CreateFolderArgsDecoder implements ReducerArgDecoder<CreateFolderArgs> {
  const CreateFolderArgsDecoder();

  @override
  CreateFolderArgs decode(BsatnDecoder decoder) {
    final path = decoder.readString();
    final name = decoder.readString();
    return CreateFolderArgs(path: path, name: name);
  }
}

class CreateNoteArgs {
  CreateNoteArgs({required this.title, required this.content});

  final String title;

  final String content;
}

class CreateNoteArgsDecoder implements ReducerArgDecoder<CreateNoteArgs> {
  const CreateNoteArgsDecoder();

  @override
  CreateNoteArgs decode(BsatnDecoder decoder) {
    final title = decoder.readString();
    final content = decoder.readString();
    return CreateNoteArgs(title: title, content: content);
  }
}

class CreateNotesBulkArgs {
  CreateNotesBulkArgs({required this.count, required this.titlePrefix});

  final int count;

  final String titlePrefix;
}

class CreateNotesBulkArgsDecoder
    implements ReducerArgDecoder<CreateNotesBulkArgs> {
  const CreateNotesBulkArgsDecoder();

  @override
  CreateNotesBulkArgs decode(BsatnDecoder decoder) {
    final count = decoder.readU32();
    final titlePrefix = decoder.readString();
    return CreateNotesBulkArgs(count: count, titlePrefix: titlePrefix);
  }
}

class CreateOptionalItemArgs {
  CreateOptionalItemArgs({
    required this.id,
    required this.nickname,
    required this.score,
    required this.resolvedAt,
  });

  final int id;

  final String? nickname;

  final Int64? score;

  final Int64? resolvedAt;
}

class CreateOptionalItemArgsDecoder
    implements ReducerArgDecoder<CreateOptionalItemArgs> {
  const CreateOptionalItemArgsDecoder();

  @override
  CreateOptionalItemArgs decode(BsatnDecoder decoder) {
    final id = decoder.readU32();
    final nickname = decoder.readOption<String>(() => decoder.readString());
    final score = decoder.readOption<Int64>(() => decoder.readU64());
    final resolvedAt = decoder.readOption<Int64>(() => decoder.readU64());
    return CreateOptionalItemArgs(
      id: id,
      nickname: nickname,
      score: score,
      resolvedAt: resolvedAt,
    );
  }
}

class CreateSingleFieldArgs {
  CreateSingleFieldArgs({required this.id});

  final int id;
}

class CreateSingleFieldArgsDecoder
    implements ReducerArgDecoder<CreateSingleFieldArgs> {
  const CreateSingleFieldArgsDecoder();

  @override
  CreateSingleFieldArgs decode(BsatnDecoder decoder) {
    final id = decoder.readU32();
    return CreateSingleFieldArgs(id: id);
  }
}

class CreateTaggedItemArgs {
  CreateTaggedItemArgs({
    required this.id,
    required this.name,
    required this.tagIds,
    required this.labels,
  });

  final int id;

  final String name;

  final List<Int64> tagIds;

  final List<String> labels;
}

class CreateTaggedItemArgsDecoder
    implements ReducerArgDecoder<CreateTaggedItemArgs> {
  const CreateTaggedItemArgsDecoder();

  @override
  CreateTaggedItemArgs decode(BsatnDecoder decoder) {
    final id = decoder.readU32();
    final name = decoder.readString();
    final tagIds = decoder.readArray<Int64>(() => decoder.readU64());
    final labels = decoder.readArray<String>(() => decoder.readString());
    return CreateTaggedItemArgs(
      id: id,
      name: name,
      tagIds: tagIds,
      labels: labels,
    );
  }
}

class DeleteAllFoldersArgs {
  DeleteAllFoldersArgs();
}

class DeleteAllFoldersArgsDecoder
    implements ReducerArgDecoder<DeleteAllFoldersArgs> {
  const DeleteAllFoldersArgsDecoder();

  @override
  DeleteAllFoldersArgs decode(BsatnDecoder decoder) {
    return DeleteAllFoldersArgs();
  }
}

class DeleteAllNotesArgs {
  DeleteAllNotesArgs();
}

class DeleteAllNotesArgsDecoder
    implements ReducerArgDecoder<DeleteAllNotesArgs> {
  const DeleteAllNotesArgsDecoder();

  @override
  DeleteAllNotesArgs decode(BsatnDecoder decoder) {
    return DeleteAllNotesArgs();
  }
}

class DeleteFolderArgs {
  DeleteFolderArgs({required this.path});

  final String path;
}

class DeleteFolderArgsDecoder implements ReducerArgDecoder<DeleteFolderArgs> {
  const DeleteFolderArgsDecoder();

  @override
  DeleteFolderArgs decode(BsatnDecoder decoder) {
    final path = decoder.readString();
    return DeleteFolderArgs(path: path);
  }
}

class DeleteNoteArgs {
  DeleteNoteArgs({required this.noteId});

  final int noteId;
}

class DeleteNoteArgsDecoder implements ReducerArgDecoder<DeleteNoteArgs> {
  const DeleteNoteArgsDecoder();

  @override
  DeleteNoteArgs decode(BsatnDecoder decoder) {
    final noteId = decoder.readU32();
    return DeleteNoteArgs(noteId: noteId);
  }
}

class DeleteScoreLinesArgs {
  DeleteScoreLinesArgs({required this.team});

  final String team;
}

class DeleteScoreLinesArgsDecoder
    implements ReducerArgDecoder<DeleteScoreLinesArgs> {
  const DeleteScoreLinesArgsDecoder();

  @override
  DeleteScoreLinesArgs decode(BsatnDecoder decoder) {
    final team = decoder.readString();
    return DeleteScoreLinesArgs(team: team);
  }
}

class DiagInsertFiveArgs {
  DiagInsertFiveArgs();
}

class DiagInsertFiveArgsDecoder
    implements ReducerArgDecoder<DiagInsertFiveArgs> {
  const DiagInsertFiveArgsDecoder();

  @override
  DiagInsertFiveArgs decode(BsatnDecoder decoder) {
    return DiagInsertFiveArgs();
  }
}

class MixedNoteBatchArgs {
  MixedNoteBatchArgs({
    required this.inserts,
    required this.updates,
    required this.deletes,
    required this.marker,
  });

  final int inserts;

  final int updates;

  final int deletes;

  final String marker;
}

class MixedNoteBatchArgsDecoder
    implements ReducerArgDecoder<MixedNoteBatchArgs> {
  const MixedNoteBatchArgsDecoder();

  @override
  MixedNoteBatchArgs decode(BsatnDecoder decoder) {
    final inserts = decoder.readU32();
    final updates = decoder.readU32();
    final deletes = decoder.readU32();
    final marker = decoder.readString();
    return MixedNoteBatchArgs(
      inserts: inserts,
      updates: updates,
      deletes: deletes,
      marker: marker,
    );
  }
}

class MoveToArgs {
  MoveToArgs({required this.id, required this.position});

  final Int64 id;

  final ServerPosition position;
}

class MoveToArgsDecoder implements ReducerArgDecoder<MoveToArgs> {
  const MoveToArgsDecoder();

  @override
  MoveToArgs decode(BsatnDecoder decoder) {
    final id = decoder.readU64();
    final position = ServerPosition.decodeBsatn(decoder);
    return MoveToArgs(id: id, position: position);
  }
}

class MutateRandomEntitiesArgs {
  MutateRandomEntitiesArgs({required this.count, required this.seed});

  final int count;

  final Int64 seed;
}

class MutateRandomEntitiesArgsDecoder
    implements ReducerArgDecoder<MutateRandomEntitiesArgs> {
  const MutateRandomEntitiesArgsDecoder();

  @override
  MutateRandomEntitiesArgs decode(BsatnDecoder decoder) {
    final count = decoder.readU32();
    final seed = decoder.readU64();
    return MutateRandomEntitiesArgs(count: count, seed: seed);
  }
}

class NoOpArgs {
  NoOpArgs();
}

class NoOpArgsDecoder implements ReducerArgDecoder<NoOpArgs> {
  const NoOpArgsDecoder();

  @override
  NoOpArgs decode(BsatnDecoder decoder) {
    return NoOpArgs();
  }
}

class OptIntoForgetOnDisconnectArgs {
  OptIntoForgetOnDisconnectArgs();
}

class OptIntoForgetOnDisconnectArgsDecoder
    implements ReducerArgDecoder<OptIntoForgetOnDisconnectArgs> {
  const OptIntoForgetOnDisconnectArgsDecoder();

  @override
  OptIntoForgetOnDisconnectArgs decode(BsatnDecoder decoder) {
    return OptIntoForgetOnDisconnectArgs();
  }
}

class ReducerReturnsErrArgs {
  ReducerReturnsErrArgs({required this.message});

  final String message;
}

class ReducerReturnsErrArgsDecoder
    implements ReducerArgDecoder<ReducerReturnsErrArgs> {
  const ReducerReturnsErrArgsDecoder();

  @override
  ReducerReturnsErrArgs decode(BsatnDecoder decoder) {
    final message = decoder.readString();
    return ReducerReturnsErrArgs(message: message);
  }
}

class ReducerThatPanicsArgs {
  ReducerThatPanicsArgs();
}

class ReducerThatPanicsArgsDecoder
    implements ReducerArgDecoder<ReducerThatPanicsArgs> {
  const ReducerThatPanicsArgsDecoder();

  @override
  ReducerThatPanicsArgs decode(BsatnDecoder decoder) {
    return ReducerThatPanicsArgs();
  }
}

class RenameStageArgs {
  RenameStageArgs({required this.stageId, required this.new_});

  final int stageId;

  final String new_;
}

class RenameStageArgsDecoder implements ReducerArgDecoder<RenameStageArgs> {
  const RenameStageArgsDecoder();

  @override
  RenameStageArgs decode(BsatnDecoder decoder) {
    final stageId = decoder.readU32();
    final new_ = decoder.readString();
    return RenameStageArgs(stageId: stageId, new_: new_);
  }
}

class UpdateAllNotesArgs {
  UpdateAllNotesArgs({required this.newContent});

  final String newContent;
}

class UpdateAllNotesArgsDecoder
    implements ReducerArgDecoder<UpdateAllNotesArgs> {
  const UpdateAllNotesArgsDecoder();

  @override
  UpdateAllNotesArgs decode(BsatnDecoder decoder) {
    final newContent = decoder.readString();
    return UpdateAllNotesArgs(newContent: newContent);
  }
}

class UpdateNoteArgs {
  UpdateNoteArgs({
    required this.noteId,
    required this.title,
    required this.content,
  });

  final int noteId;

  final String title;

  final String content;
}

class UpdateNoteArgsDecoder implements ReducerArgDecoder<UpdateNoteArgs> {
  const UpdateNoteArgsDecoder();

  @override
  UpdateNoteArgs decode(BsatnDecoder decoder) {
    final noteId = decoder.readU32();
    final title = decoder.readString();
    final content = decoder.readString();
    return UpdateNoteArgs(noteId: noteId, title: title, content: content);
  }
}

class UpdateNoteGuardedArgs {
  UpdateNoteGuardedArgs({required this.noteId, required this.content});

  final int noteId;

  final String content;
}

class UpdateNoteGuardedArgsDecoder
    implements ReducerArgDecoder<UpdateNoteGuardedArgs> {
  const UpdateNoteGuardedArgsDecoder();

  @override
  UpdateNoteGuardedArgs decode(BsatnDecoder decoder) {
    final noteId = decoder.readU32();
    final content = decoder.readString();
    return UpdateNoteGuardedArgs(noteId: noteId, content: content);
  }
}

const addOwnedItemDef = ReducerDef<AddOwnedItemArgs>(
  'add_owned_item',
  AddOwnedItemArgsDecoder(),
);
const addScoreLineDef = ReducerDef<AddScoreLineArgs>(
  'add_score_line',
  AddScoreLineArgsDecoder(),
);
const bulkInsertEntitiesDef = ReducerDef<BulkInsertEntitiesArgs>(
  'bulk_insert_entities',
  BulkInsertEntitiesArgsDecoder(),
);
const createCadenceItemDef = ReducerDef<CreateCadenceItemArgs>(
  'create_cadence_item',
  CreateCadenceItemArgsDecoder(),
);
const createFolderDef = ReducerDef<CreateFolderArgs>(
  'create_folder',
  CreateFolderArgsDecoder(),
);
const createNoteDef = ReducerDef<CreateNoteArgs>(
  'create_note',
  CreateNoteArgsDecoder(),
);
const createNotesBulkDef = ReducerDef<CreateNotesBulkArgs>(
  'create_notes_bulk',
  CreateNotesBulkArgsDecoder(),
);
const createOptionalItemDef = ReducerDef<CreateOptionalItemArgs>(
  'create_optional_item',
  CreateOptionalItemArgsDecoder(),
);
const createSingleFieldDef = ReducerDef<CreateSingleFieldArgs>(
  'create_single_field',
  CreateSingleFieldArgsDecoder(),
);
const createTaggedItemDef = ReducerDef<CreateTaggedItemArgs>(
  'create_tagged_item',
  CreateTaggedItemArgsDecoder(),
);
const deleteAllFoldersDef = ReducerDef<DeleteAllFoldersArgs>(
  'delete_all_folders',
  DeleteAllFoldersArgsDecoder(),
);
const deleteAllNotesDef = ReducerDef<DeleteAllNotesArgs>(
  'delete_all_notes',
  DeleteAllNotesArgsDecoder(),
);
const deleteFolderDef = ReducerDef<DeleteFolderArgs>(
  'delete_folder',
  DeleteFolderArgsDecoder(),
);
const deleteNoteDef = ReducerDef<DeleteNoteArgs>(
  'delete_note',
  DeleteNoteArgsDecoder(),
);
const deleteScoreLinesDef = ReducerDef<DeleteScoreLinesArgs>(
  'delete_score_lines',
  DeleteScoreLinesArgsDecoder(),
);
const diagInsertFiveDef = ReducerDef<DiagInsertFiveArgs>(
  'diag_insert_five',
  DiagInsertFiveArgsDecoder(),
);
const mixedNoteBatchDef = ReducerDef<MixedNoteBatchArgs>(
  'mixed_note_batch',
  MixedNoteBatchArgsDecoder(),
);
const moveToDef = ReducerDef<MoveToArgs>('move_to', MoveToArgsDecoder());
const mutateRandomEntitiesDef = ReducerDef<MutateRandomEntitiesArgs>(
  'mutate_random_entities',
  MutateRandomEntitiesArgsDecoder(),
);
const noOpDef = ReducerDef<NoOpArgs>('no_op', NoOpArgsDecoder());
const optIntoForgetOnDisconnectDef = ReducerDef<OptIntoForgetOnDisconnectArgs>(
  'opt_into_forget_on_disconnect',
  OptIntoForgetOnDisconnectArgsDecoder(),
);
const reducerReturnsErrDef = ReducerDef<ReducerReturnsErrArgs>(
  'reducer_returns_err',
  ReducerReturnsErrArgsDecoder(),
);
const reducerThatPanicsDef = ReducerDef<ReducerThatPanicsArgs>(
  'reducer_that_panics',
  ReducerThatPanicsArgsDecoder(),
);
const renameStageDef = ReducerDef<RenameStageArgs>(
  'rename_stage',
  RenameStageArgsDecoder(),
);
const updateAllNotesDef = ReducerDef<UpdateAllNotesArgs>(
  'update_all_notes',
  UpdateAllNotesArgsDecoder(),
);
const updateNoteDef = ReducerDef<UpdateNoteArgs>(
  'update_note',
  UpdateNoteArgsDecoder(),
);
const updateNoteGuardedDef = ReducerDef<UpdateNoteGuardedArgs>(
  'update_note_guarded',
  UpdateNoteGuardedArgsDecoder(),
);
