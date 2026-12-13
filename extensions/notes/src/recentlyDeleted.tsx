import {
  Action,
  ActionPanel,
  Alert,
  Color,
  Icon,
  List,
  Toast,
  confirmAlert,
  showToast,
} from "@raycast/api";
import { useCallback, useEffect, useState } from "react";
import { getNotesDirectory } from "./lib/config";
import {
  StoredNote,
  TRASH_RETENTION_DAYS,
  deleteFromTrashNow,
  listTrash,
  purgeExpiredTrash,
  restoreNote,
  trashDaysLeft,
} from "./lib/trashArchive";

function daysLeftAccessory(note: StoredNote): List.Item.Accessory {
  if (note.deletedAtMs === undefined) {
    return { text: "Kept", tooltip: "Not deleted by Notes, never purged" };
  }
  const days = trashDaysLeft(note.deletedAtMs, Date.now());
  return {
    tag: {
      value: days <= 1 ? "Last day" : `${days} days left`,
      color: days <= 3 ? Color.Red : Color.SecondaryText,
    },
    tooltip: `Deleted ${new Date(note.deletedAtMs).toLocaleString()}`,
  };
}

export default function RecentlyDeletedCommand() {
  const [notes, setNotes] = useState<StoredNote[]>([]);
  const [isLoading, setIsLoading] = useState(true);

  const reload = useCallback(async () => {
    try {
      setIsLoading(true);
      const notesDir = getNotesDirectory();
      await purgeExpiredTrash(notesDir);
      setNotes(await listTrash(notesDir));
    } catch (error) {
      await showToast({
        style: Toast.Style.Failure,
        title: "Failed to load deleted notes",
        message: error instanceof Error ? error.message : "Unknown error",
      });
    } finally {
      setIsLoading(false);
    }
  }, []);

  useEffect(() => {
    reload();
  }, [reload]);

  async function handleRestore(note: StoredNote) {
    try {
      const restored = await restoreNote(note.path, getNotesDirectory());
      await reload();
      await showToast({
        style: Toast.Style.Success,
        title: "Note restored",
        message: restored.split("/").pop(),
      });
    } catch (error) {
      await showToast({
        style: Toast.Style.Failure,
        title: "Failed to restore note",
        message: error instanceof Error ? error.message : "Unknown error",
      });
    }
  }

  async function handleDeleteNow(note: StoredNote) {
    const confirmed = await confirmAlert({
      title: "Delete now?",
      message: `"${note.title}" moves to the macOS Trash.`,
      primaryAction: { title: "Delete", style: Alert.ActionStyle.Destructive },
    });
    if (!confirmed) {
      return;
    }
    try {
      await deleteFromTrashNow(note.path);
      await reload();
      await showToast({
        style: Toast.Style.Success,
        title: "Note moved to the macOS Trash",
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
      searchBarPlaceholder="Search deleted notes..."
      navigationTitle="Recently Deleted"
    >
      <List.EmptyView
        icon={Icon.Trash}
        title="No deleted notes"
        description={`Deleted notes stay here for ${TRASH_RETENTION_DAYS} days`}
      />
      <List.Section
        title={`Kept for ${TRASH_RETENTION_DAYS} days, then moved to the macOS Trash`}
        subtitle={`${notes.length}`}
      >
        {notes.map((note) => (
          <List.Item
            key={note.path}
            id={note.path}
            icon={Icon.Document}
            title={note.title}
            keywords={[note.content.slice(0, 2000)]}
            accessories={[daysLeftAccessory(note)]}
            detail={<List.Item.Detail markdown={note.content} />}
            actions={
              <ActionPanel>
                <Action
                  title="Restore Note"
                  icon={Icon.ArrowCounterClockwise}
                  onAction={() => handleRestore(note)}
                />
                <Action.CopyToClipboard
                  title="Copy Note"
                  content={note.content}
                  shortcut={{ modifiers: ["cmd"], key: "c" }}
                />
                <Action.ShowInFinder
                  path={note.path}
                  shortcut={{ modifiers: ["cmd", "shift"], key: "f" }}
                />
                <Action
                  title="Delete Now"
                  icon={Icon.Trash}
                  style={Action.Style.Destructive}
                  shortcut={{ modifiers: ["ctrl"], key: "x" }}
                  onAction={() => handleDeleteNow(note)}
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
