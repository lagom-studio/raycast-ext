import {
  Action,
  ActionPanel,
  Icon,
  List,
  Toast,
  showToast,
} from "@raycast/api";
import { useCallback, useEffect, useState } from "react";
import { getNotesDirectory } from "./lib/config";
import {
  StoredNote,
  TRASH_RETENTION_DAYS,
  listArchive,
  moveNoteToTrash,
  restoreNote,
} from "./lib/trashArchive";

export default function ArchivedNotesCommand() {
  const [notes, setNotes] = useState<StoredNote[]>([]);
  const [isLoading, setIsLoading] = useState(true);

  const reload = useCallback(async () => {
    try {
      setIsLoading(true);
      setNotes(await listArchive(getNotesDirectory()));
    } catch (error) {
      await showToast({
        style: Toast.Style.Failure,
        title: "Failed to load archived notes",
        message: error instanceof Error ? error.message : "Unknown error",
      });
    } finally {
      setIsLoading(false);
    }
  }, []);

  useEffect(() => {
    reload();
  }, [reload]);

  async function handleUnarchive(note: StoredNote) {
    try {
      const restored = await restoreNote(note.path, getNotesDirectory());
      await reload();
      await showToast({
        style: Toast.Style.Success,
        title: "Note unarchived",
        message: restored.split("/").pop(),
      });
    } catch (error) {
      await showToast({
        style: Toast.Style.Failure,
        title: "Failed to unarchive note",
        message: error instanceof Error ? error.message : "Unknown error",
      });
    }
  }

  async function handleDelete(note: StoredNote) {
    try {
      await moveNoteToTrash(note.path);
      await reload();
      await showToast({
        style: Toast.Style.Success,
        title: "Note moved to Recently Deleted",
        message: `Kept for ${TRASH_RETENTION_DAYS} days`,
      });
    } catch (error) {
      await showToast({
        style: Toast.Style.Failure,
        title: "Failed to delete note",
        message: error instanceof Error ? error.message : "Unknown error",
      });
    }
  }

  return (
    <List
      isLoading={isLoading}
      isShowingDetail={notes.length > 0}
      searchBarPlaceholder="Search archived notes..."
      navigationTitle="Archived Notes"
    >
      <List.EmptyView
        icon={Icon.Tray}
        title="No archived notes"
        description="Archive a note with ⌃X in the window or Browse Notes"
      />
      <List.Section title="Archived" subtitle={`${notes.length}`}>
        {notes.map((note) => (
          <List.Item
            key={note.path}
            id={note.path}
            icon={Icon.Tray}
            title={note.title}
            keywords={[note.content.slice(0, 2000)]}
            accessories={[
              { date: new Date(note.mtimeMs), tooltip: "Last modified" },
            ]}
            detail={<List.Item.Detail markdown={note.content} />}
            actions={
              <ActionPanel>
                <Action
                  title="Unarchive Note"
                  icon={Icon.ArrowCounterClockwise}
                  onAction={() => handleUnarchive(note)}
                />
                <Action.CopyToClipboard
                  title="Copy Note"
                  content={note.content}
                  shortcut={{ modifiers: ["cmd"], key: "c" }}
                />
                <Action.OpenWith
                  path={note.path}
                  shortcut={{ modifiers: ["cmd"], key: "o" }}
                />
                <Action.ShowInFinder
                  path={note.path}
                  shortcut={{ modifiers: ["cmd", "shift"], key: "f" }}
                />
                <Action
                  title="Delete Note"
                  icon={Icon.Trash}
                  style={Action.Style.Destructive}
                  shortcut={{ modifiers: ["ctrl", "shift"], key: "x" }}
                  onAction={() => handleDelete(note)}
                />
                <Action
                  title="Reload"
                  icon={Icon.ArrowClockwise}
                  shortcut={{ modifiers: ["cmd"], key: "r" }}
                  onAction={reload}
                />
              </ActionPanel>
            }
          />
        ))}
      </List.Section>
    </List>
  );
}
