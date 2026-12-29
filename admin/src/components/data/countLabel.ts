// "1 mailbox", "9 mailboxes": the singular for a count of one, whether it is the page's rows or the server's total.
export function countLabel(n: number, noun: string): string {
    return `${n.toLocaleString()} ${n === 1 ? singular(noun) : noun}`;
}

function singular(noun: string): string {
    if (/ies$/.test(noun)) return noun.replace(/ies$/, "y");
    if (/(ss|x|ch|sh)es$/.test(noun)) return noun.replace(/es$/, "");
    return noun.replace(/s$/, "");
}
