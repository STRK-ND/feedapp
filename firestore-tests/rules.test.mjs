// Firestore security-rule tests (firestore-row-level-security spec).
// Run with: npm test   (from firestore-tests/, uses the local Firestore emulator)
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { initializeTestEnvironment, assertSucceeds, assertFails } from '@firebase/rules-unit-testing';
import { doc, setDoc, getDoc, deleteDoc } from 'firebase/firestore';

const rules = readFileSync(new URL('../firestore.rules', import.meta.url), 'utf8');
const testEnv = await initializeTestEnvironment({
  projectId: 'demo-curated-feeds',
  firestore: { rules },
});

const owner = () => testEnv.authenticatedContext('user-a').firestore();
const other = () => testEnv.authenticatedContext('user-b').firestore();
const anon = () => testEnv.unauthenticatedContext().firestore();

const validArticle = {
  payload: {
    id: 'a1',
    title: 'Title',
    pubDate: 1,
    isRead: false,
    isSaved: false,
  },
  updatedAt: 1000,
};

test.beforeEach(() => testEnv.clearFirestore());
test.after(() => testEnv.cleanup());

test('owner can read and write their own documents', async () => {
  await assertSucceeds(setDoc(doc(owner(), 'users/user-a/settings/main'), { values: { a: 1 }, updatedAt: 1 }));
  await assertSucceeds(setDoc(doc(owner(), 'users/user-a/articles/a1'), validArticle));
  await assertSucceeds(setDoc(doc(owner(), 'users/user-a/sources/main'), {
    subscribedSourceIds: ['verge'],
    customSources: [],
    updatedAt: 1,
  }));
  await assertSucceeds(setDoc(doc(owner(), 'users/user-a/sync_state/main'), { deletions: {} }));
  await assertSucceeds(setDoc(doc(owner(), 'users/user-a'), {
    displayName: 'A',
    email: 'a@example.com',
    photoUrl: null,
    isPro: false,
    createdAt: 1,
    updatedAt: 1,
  }));
  await assertSucceeds(getDoc(doc(owner(), 'users/user-a/settings/main')));
});

test('another user cannot read or write the first user\'s data', async () => {
  await testEnv.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), 'users/user-a/settings/main'), { values: { a: 1 }, updatedAt: 1 });
  });
  await assertFails(getDoc(doc(other(), 'users/user-a/settings/main')));
  await assertFails(setDoc(doc(other(), 'users/user-a/articles/a1'), validArticle));
});

test('signed-out clients are denied', async () => {
  await assertFails(getDoc(doc(anon(), 'users/user-a/settings/main')));
  await assertFails(setDoc(doc(anon(), 'users/user-a/articles/a1'), validArticle));
});

test('unknown subcollections are denied', async () => {
  await assertFails(setDoc(doc(owner(), 'users/user-a/unknown/one'), { x: 1 }));
  await assertFails(setDoc(doc(owner(), 'users/user-a/settings/other'), { values: {}, updatedAt: 1 }));
});

test('malformed documents are rejected', async () => {
  await assertFails(setDoc(doc(owner(), 'users/user-a/settings/main'), {
    values: 'not-a-map',
    updatedAt: 1,
  }));
  await assertFails(setDoc(doc(owner(), 'users/user-a/settings/main'), {
    values: {},
    updatedAt: 1,
    extra: true,
  }));
  await assertFails(setDoc(doc(owner(), 'users/user-a/articles/a1'), {
    payload: { ...validArticle.payload, title: 'x'.repeat(2000) },
    updatedAt: 1,
  }));
  await assertFails(setDoc(doc(owner(), 'users/user-a/articles/a1'), {
    payload: { ...validArticle.payload, unexpected: 1 },
    updatedAt: 1,
  }));
  await assertFails(setDoc(doc(owner(), 'users/user-a/sources/main'), {
    subscribedSourceIds: 'not-a-list',
    customSources: [],
    updatedAt: 1,
  }));
});

test('documents outside the user tree are denied', async () => {
  await assertFails(getDoc(doc(owner(), 'global/config')));
  await assertFails(setDoc(doc(owner(), 'global/config'), { x: 1 }));
});

test('owner can delete their own article and write a pro flag update', async () => {
  await testEnv.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), 'users/user-a/articles/a1'), validArticle);
    await setDoc(doc(ctx.firestore(), 'users/user-a'), {
      displayName: 'A',
      email: 'a@example.com',
      isPro: false,
      createdAt: 1,
      updatedAt: 1,
    });
  });
  await assertSucceeds(deleteDoc(doc(owner(), 'users/user-a/articles/a1')));
  await assertSucceeds(setDoc(doc(owner(), 'users/user-a'), {
    isPro: true,
    proProductId: 'pro_monthly',
    updatedAt: 2,
  }, { merge: true }));
});
