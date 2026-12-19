export default interface Category {
    id: string;

    title: string;
    color: string;
    position: number;
    clear_on_reply?: boolean;

    updated_at: Date;
    created_at: Date;
}
