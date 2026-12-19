// Files that came with a message, listed under its body.

import { DownloadIcon, PaperclipIcon } from "lucide-react";
import toast from "react-hot-toast/headless";
import downloadAttachment from "@/lib/api/client/app/unibox/downloadAttachment";
import type { ReceivedAttachment } from "@/lib/api/models/app/unibox/UniboxEmail";
import formatBytes from "@/lib/helper/formatBytes";

export default function MessageAttachments({ emailId, files }: { emailId: string; files: ReceivedAttachment[] }) {
    const download = (file: ReceivedAttachment) =>
        downloadAttachment(emailId, file).catch(() => toast.error("Couldn't download the file. Try again."));
    return (
        <ul className="mt-3 flex flex-wrap gap-1.5" aria-label="Attachments">
            {files.map((file) => (
                <li key={file.id} className="min-w-0 max-w-full">
                    <button
                        type="button"
                        onClick={() => void download(file)}
                        disabled={!file.available}
                        className="inline-flex items-center gap-1.5 max-w-full h-7 rounded-md border border-slate-200 px-2 text-[11.5px] text-slate-500 enabled:hover:bg-slate-50 transition-colors"
                    >
                        <PaperclipIcon className="w-3 h-3 shrink-0" />
                        <span className="truncate text-slate-700">{file.filename || "Unnamed file"}</span>
                        <span className="shrink-0">
                            {formatBytes(file.size)}
                            {!file.available && ", only in the mailbox"}
                        </span>
                        {file.available && <DownloadIcon aria-label="Download" className="w-3 h-3 shrink-0" />}
                    </button>
                </li>
            ))}
        </ul>
    );
}
