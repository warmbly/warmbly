import type Service from "./Service";

export default interface AddEmail {
    email: string;
    warmup_days?: number;
    name: string;
    smtp: Service;
    imap: Service;
}
