import { useSyncExternalStore } from "react";
import en from "./locales/en";
import ru from "./locales/ru";
const languages: Record<string, {name: string; messages: Record<string,string>}> = { en: {name:"English",messages:en}, ru:{name:"Русский",messages:ru} };
let language = localStorage.getItem("portkeeper.language") || navigator.language.split("-")[0];
if (!languages[language]) language = "en";
document.documentElement.lang = language;
const listeners = new Set<() => void>();
export function t(key: string, params: Record<string, string | number> = {}) { const message = languages[language].messages[key] ?? (en as Record<string,string>)[key] ?? key; return message.replace(/\{(\w+)\}/g, (match, name) => String(params[name] ?? match)); }
export function formatDate(value: string) {
 const date = new Date(value);
 if (Number.isNaN(date.getTime())) return "—";
 const pad = (n: number) => String(n).padStart(2, "0");
 return pad(date.getDate()) + "." + pad(date.getMonth() + 1) + "." + String(date.getFullYear()).padStart(4, "0") + " " + pad(date.getHours()) + ":" + pad(date.getMinutes()) + ":" + pad(date.getSeconds());
}
export function phaseLabel(phase: string) { const key = "phase_" + phase; const label = t(key); return label === key ? phase : label; }
export function useLanguage() { return useSyncExternalStore(fn => { listeners.add(fn); return () => {listeners.delete(fn);}; }, () => language); }
export function LanguageSelector() {
 const value = useLanguage();
 return <select className="language-selector" aria-label="Language / Язык" value={value} onChange={e => {language=e.target.value; localStorage.setItem("portkeeper.language",language); document.documentElement.lang=language; listeners.forEach(fn=>fn());}}><option value="en">🇬🇧 en</option><option value="ru">🇷🇺 ru</option></select>;
}
