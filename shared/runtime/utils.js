/**
 * THE LAST OF FPL — Shared Utilities Module (ESM)
 * Common helper functions used across pages.
 */

// ---- Debounce ----
export function debounce(fn, delay = 150) {
  let timeoutId;
  return (...args) => {
    clearTimeout(timeoutId);
    timeoutId = setTimeout(() => fn(...args), delay);
  };
}

// ---- Throttle ----
export function throttle(fn, limit = 100) {
  let inThrottle;
  return (...args) => {
    if (!inThrottle) { fn(...args); inThrottle = true; setTimeout(() => inThrottle = false, limit); }
  };
}

// ---- Format Date ----
export function formatDate(date, options = {}) {
  const d = date instanceof Date ? date : new Date(date);
  if (isNaN(d.getTime())) return '—';
  return d.toLocaleDateString('en-GB', { day: '2-digit', month: 'short', year: 'numeric', ...options });
}

export function formatDateTime(date) {
  return formatDate(date, { hour: '2-digit', minute: '2-digit', hour12: false });
}

// ---- Format Number ----
export function formatNumber(num, decimals = 0) {
  if (num === null || num === undefined || isNaN(Number(num))) return '—';
  return Number(num).toLocaleString('en-GB', { minimumFractionDigits: decimals, maximumFractionDigits: decimals });
}

// ---- Clamp ----
export function clamp(value, min, max) {
  return Math.max(min, Math.min(max, value));
}

// ---- Generate ID ----
export function generateId(prefix = 'id') {
  return `${prefix}-${Date.now()}-${Math.random().toString(36).slice(2, 9)}`;
}

// ---- Deep Clone ----
export function deepClone(obj) {
  return JSON.parse(JSON.stringify(obj));
}

// ---- Class Name Helper ----
export function classNames(...args) {
  return args.flatMap(arg => {
    if (!arg) return [];
    if (typeof arg === 'string') return arg.split(' ').filter(Boolean);
    if (Array.isArray(arg)) return classNames(...arg);
    if (typeof arg === 'object') return Object.entries(arg).filter(([, v]) => v).map(([k]) => k);
    return [];
  }).join(' ');
}

// ---- Query String Helpers ----
export function getQueryParam(name) {
  const url = new URL(window.location.href);
  return url.searchParams.get(name);
}

export function setQueryParam(name, value) {
  const url = new URL(window.location.href);
  if (value === null || value === '') url.searchParams.delete(name);
  else url.searchParams.set(name, value);
  window.history.replaceState({}, '', url);
}

export function getQueryParams() {
  const url = new URL(window.location.href);
  const params = {};
  url.searchParams.forEach((v, k) => params[k] = v);
  return params;
}

// ---- DOM Helpers ----
export function $(selector, root = document) { return root.querySelector(selector); }
export function $$(selector, root = document) { return Array.from(root.querySelectorAll(selector)); }

export function createElement(tag, attrs = {}, children = []) {
  const el = document.createElement(tag);
  Object.entries(attrs).forEach(([key, value]) => {
    if (key === 'class') el.className = value;
    else if (key === 'style' && typeof value === 'object') Object.assign(el.style, value);
    else if (key.startsWith('on') && typeof value === 'function') el.addEventListener(key.slice(2).toLowerCase(), value);
    else el.setAttribute(key, value);
  });
  children.forEach(child => {
    if (typeof child === 'string') el.appendChild(document.createTextNode(child));
    else if (child instanceof Node) el.appendChild(child);
  });
  return el;
}

export function removeChildren(element) {
  while (element.firstChild) element.removeChild(element.firstChild);
}

// ---- Animation Helpers ----
export function animateElement(element, keyframes, options = {}) {
  if (window.matchMedia('(prefers-reduced-motion: reduce)').matches) {
    Object.assign(element.style, keyframes[keyframes.length - 1] || {});
    return Promise.resolve();
  }
  return element.animate(keyframes, { duration: 300, easing: 'cubic-bezier(0.22, 0.61, 0.36, 1)', fill: 'forwards', ...options }).finished;
}

export function staggerElements(elements, baseDelay = 50, animationFn) {
  return elements.map((el, i) => {
    const delay = i * baseDelay;
    return animationFn(el).then(() => new Promise(r => setTimeout(r, delay)));
  });
}

// ---- Storage Helpers ----
export function getStorage(key, defaultValue = null) {
  try { const val = localStorage.getItem(key); return val ? JSON.parse(val) : defaultValue; } catch { return defaultValue; }
}

export function setStorage(key, value) {
  try { localStorage.setItem(key, JSON.stringify(value)); return true; } catch { return false; }
}

// ---- Match Status Helpers ----
export function formatMatchStatus(status) {
  const s = String(status || 'PENDING').trim().toUpperCase();
  return ['PENDING', 'LIVE', 'IN_PROGRESS', 'IN PROGRESS', 'COMPLETED', 'FINISHED'].includes(s) ? s : 'PENDING';
}

export function isLiveStatus(status) {
  const s = formatMatchStatus(status);
  return ['LIVE', 'IN_PROGRESS', 'IN PROGRESS'].includes(s);
}

export function isCompletedStatus(status) {
  return formatMatchStatus(status) === 'COMPLETED';
}

// ---- Player State Helpers ----
export function getStateDisplayName(state) {
  const normalized = normalizeStatus(state);
  const labels = { SAFE: 'SAFE', NORMAL: 'NORMAL', DANGER: 'DANGER', ELIMINATED: 'ELIMINATED' };
  return labels[normalized] || 'NORMAL';
}

export function getStateColor(state) {
  const normalized = normalizeStatus(state);
  const colors = { SAFE: 'var(--safe)', NORMAL: 'var(--normal)', DANGER: 'var(--danger)', ELIMINATED: 'var(--elim)' };
  return colors[normalized] || 'var(--normal)';
}

// Re-export normalizeStatus from tournament-data to avoid circular deps
import { normalizeStatus } from './tournament-data.js';
export { normalizeStatus };

// ---- Export all ----
export default {
  debounce, throttle, formatDate, formatDateTime, formatNumber, clamp,
  generateId, deepClone, classNames, getQueryParam, setQueryParam, getQueryParams,
  $, $$, createElement, removeChildren, animateElement, staggerElements,
  getStorage, setStorage, formatMatchStatus, isLiveStatus, isCompletedStatus,
  getStateDisplayName, getStateColor, normalizeStatus,
};