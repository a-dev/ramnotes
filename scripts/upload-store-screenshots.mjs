#!/usr/bin/env node
// Uploads the Mac App Store screenshots in docs/store/images/ to App Store Connect.
// Usage: node scripts/upload-store-screenshots.mjs [--check-only | --dry-run] [options]
import { sign } from 'node:crypto';
import { readdir, readFile } from 'node:fs/promises';
import { join } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';

const root = fileURLToPath(new URL('../', import.meta.url));
const imagesDir = join(root, 'docs/store/images');
const bundleId = 'com.ramnotes.RAMnotes';
const base = 'https://api.appstoreconnect.apple.com';
const placementType = 'APP_SCREENSHOT';
const category = 'APP_SCREENSHOTS_AND_PREVIEWS';
const processingTimeout = 5 * 60 * 1000;

const { values } = parseArgs({
  options: {
    'key-path': { type: 'string', default: process.env.ASC_KEY_PATH },
    'key-id': { type: 'string', default: process.env.ASC_KEY_ID },
    'issuer-id': { type: 'string', default: process.env.ASC_ISSUER_ID },
    individual: { type: 'boolean' },
    'app-id': { type: 'string', default: process.env.ASC_APP_ID },
    version: { type: 'string' },
    'check-only': { type: 'boolean' },
    'dry-run': { type: 'boolean' },
    replace: { type: 'boolean' },
    help: { type: 'boolean', short: 'h' },
  },
});

const usage = `Usage: node scripts/upload-store-screenshots.mjs [options]

  --check-only        Validate docs/store/images/*.png. No network access.
  --dry-run           Show the changes. Do not write to App Store Connect.
  --replace           Remove screenshots that are not in docs/store/images from the version
  --key-path PATH     App Store Connect API key (.p8). Env: ASC_KEY_PATH
  --key-id ID         Env: ASC_KEY_ID
  --issuer-id ID      Team key issuer. Env: ASC_ISSUER_ID
  --individual        Use an individual key (no issuer ID)
  --app-id ID         Apple ID of the app. Default: look up ${bundleId}. Env: ASC_APP_ID
  --version X.Y.Z     Select the editable macOS version when there is more than one

The screenshots go to the primary language of the app, in file name order.
Without --replace, the script stops if the version has other screenshots.
Removed screenshots stay in the App Asset Library.`;

const editableStates = new Set([
  'PREPARE_FOR_SUBMISSION',
  'READY_FOR_REVIEW', // In a submission that is not sent, or that has unresolved issues.
  'DEVELOPER_REJECTED',
  'REJECTED',
  'METADATA_REJECTED',
  'INVALID_BINARY',
]);
const macSizes = new Set(['1280x800', '1440x900', '2560x1600', '2880x1800']);

function parsePNG(file, bytes) {
  if (bytes.subarray(0, 8).toString('hex') !== '89504e470d0a1a0a') throw new Error(`${file}: not a PNG file.`);
  const width = bytes.readUInt32BE(16);
  const height = bytes.readUInt32BE(20);
  const colorType = bytes[25];
  let transparent = colorType === 4 || colorType === 6;
  for (let at = 8; at + 8 <= bytes.length; at += 12 + bytes.readUInt32BE(at)) {
    if (bytes.toString('latin1', at + 4, at + 8) === 'tRNS') transparent = true;
  }
  if (transparent) throw new Error(`${file}: App Store screenshots cannot have an alpha channel.`);
  if (!macSizes.has(`${width}x${height}`))
    throw new Error(`${file}: ${width}x${height} is not a Mac screenshot size (${[...macSizes].join(', ')}).`);
  return { width, height };
}

async function loadScreenshots() {
  const files = (await readdir(imagesDir)).filter((file) => file.endsWith('.png')).sort();
  if (!files.length || files.length > 10) throw new Error(`Found ${files.length} screenshots. Use 1 to 10.`);
  const screenshots = await Promise.all(
    files.map(async (file) => {
      const bytes = await readFile(join(imagesDir, file));
      return { file, bytes, ...parsePNG(file, bytes) };
    }),
  );
  const sizes = new Set(screenshots.map(({ width, height }) => `${width}x${height}`));
  if (sizes.size > 1) throw new Error(`Use one size for all screenshots. Found ${[...sizes].join(', ')}.`);
  return screenshots;
}

async function createClient() {
  if (!values['key-path'] || !values['key-id'] || (!values.individual && !values['issuer-id']))
    throw new Error('Provide --key-path, --key-id, and either --issuer-id or --individual.');
  const privateKey = await readFile(values['key-path']);
  function jwt() {
    const now = Math.floor(Date.now() / 1000);
    const encode = (value) => Buffer.from(JSON.stringify(value)).toString('base64url');
    const unsigned = [
      encode({ alg: 'ES256', kid: values['key-id'], typ: 'JWT' }),
      encode({
        ...(values.individual ? { sub: 'user' } : { iss: values['issuer-id'] }),
        iat: now,
        exp: now + 600,
        aud: 'appstoreconnect-v1',
      }),
    ].join('.');
    const signature = sign('sha256', Buffer.from(unsigned), {
      key: privateKey,
      dsaEncoding: 'ieee-p1363',
    });
    return `${unsigned}.${signature.toString('base64url')}`;
  }
  async function api(path, method = 'GET', body) {
    const url = new URL(path, base);
    if (url.origin !== base) throw new Error('Refusing to send credentials to another host.');
    const response = await fetch(url, {
      method,
      headers: { Authorization: `Bearer ${jwt()}`, 'Content-Type': 'application/json' },
      ...(body ? { body: JSON.stringify(body) } : {}),
      signal: AbortSignal.timeout(60000),
    });
    if (response.status === 204) return {};
    const result = await response.json();
    if (!response.ok)
      throw new Error(`${method} ${url.pathname}: ${response.status} ${JSON.stringify(result.errors)}`);
    return result;
  }
  async function list(path) {
    const data = [];
    const included = [];
    for (let next = path; next; ) {
      const page = await api(next);
      data.push(...page.data);
      included.push(...(page.included ?? []));
      next = page.links?.next;
    }
    return { data, included };
  }
  return { api, list };
}

const versionState = (a) => a.appVersionState ?? a.appStoreState;

// Apple asks integrations to read group and specification IDs at run time, not to hard-code them.
async function findTarget(api, { width, height }) {
  const { data } = await api('/v1/appAssetLibraryRefData');
  const { features, imageSpecs, placementProfileGroups, placementTypes } = data[0].attributes;
  const specs = new Set(
    imageSpecs
      .filter(
        ({ dimensions: d, compatiblePlacementTypes }) =>
          compatiblePlacementTypes.includes(placementType) &&
          d.minWidth <= width &&
          width <= d.maxWidth &&
          d.minHeight <= height &&
          height <= d.maxHeight,
      )
      .map(({ specId }) => specId),
  );
  const macGroups = new Set(
    placementProfileGroups
      .filter(({ platform }) => /^MAC/.test(platform))
      .map((group) => group.placementProfileGroupId),
  );
  const mappings = placementTypes
    .find((type) => type.placementTypeId === placementType)
    .specMappings.filter((m) => macGroups.has(m.placementGroupId) && m.specs.some((spec) => specs.has(spec)));
  if (mappings.length !== 1)
    throw new Error(`Found ${mappings.length} Mac screenshot groups for ${width}x${height}.`);
  const group = mappings[0].placementGroupId;
  const limit = features
    .find((feature) => feature.featureId === 'APP_STORE_VERSIONS')
    ?.placementPolicies.flatMap((policy) => policy.groupLimits)
    .find((item) => item.groupIds.includes(group))?.maxCount;
  return { group, limit, specs: new Set(mappings[0].specs.filter((spec) => specs.has(spec))) };
}

async function readPlacements(list, localizationId, group) {
  const { data, included } = await list(
    `/v1/appStoreVersionLocalizations/${localizationId}/placements?filter[placementType]=${placementType}` +
      `&filter[placementGroup]=${group}&sort=placementGroupPosition&include=image&limit=200`,
  );
  return data.map((placement) => ({
    id: placement.id,
    state: placement.attributes.state,
    image: included.find(
      (item) => item.type === 'appAssetLibraryImages' && item.id === placement.relationships?.image?.data?.id,
    ),
  }));
}

async function uploadImage(api, libraryId, { file, bytes }) {
  const { data: image } = await api('/v1/appAssetLibraryImages', 'POST', {
    data: {
      type: 'appAssetLibraryImages',
      attributes: { fileName: file, fileSize: bytes.length, category },
      relationships: { assetLibrary: { data: { type: 'appAssetLibraries', id: libraryId } } },
    },
  });
  // The upload URLs are already signed. Do not send the App Store Connect token to them.
  await Promise.all(
    image.attributes.uploadOperations.map(async ({ method, url, offset, length, requestHeaders }) => {
      const response = await fetch(url, {
        method,
        headers: Object.fromEntries(requestHeaders.map(({ name, value }) => [name, value])),
        body: bytes.subarray(offset, offset + length),
        signal: AbortSignal.timeout(300000),
      });
      if (!response.ok) throw new Error(`${file}: upload failed with HTTP ${response.status}.`);
    }),
  );
  await api(`/v1/appAssetLibraryImages/${image.id}`, 'PATCH', {
    data: { type: 'appAssetLibraryImages', id: image.id, attributes: { uploaded: true } },
  });
  return image.id;
}

async function waitForImage(api, id, { file, width, height }, specs) {
  const deadline = Date.now() + processingTimeout;
  for (;;) {
    const { attributes } = (await api(`/v1/appAssetLibraryImages/${id}`)).data;
    if (attributes.state === 'FAILED')
      throw new Error(`${file}: processing failed: ${JSON.stringify(attributes.stateDetails)}`);
    if (attributes.imageAsset && !['AWAITING_UPLOAD', 'UPLOAD_COMPLETE'].includes(attributes.state)) {
      const { imageAsset, specId } = attributes;
      if (!specs.has(specId) || imageAsset.width !== width || imageAsset.height !== height)
        throw new Error(`${file}: processed as ${imageAsset.width}x${imageAsset.height}, specification ${specId}.`);
      return;
    }
    if (Date.now() > deadline) throw new Error(`${file}: still ${attributes.state}. Run the script again later.`);
    await sleep(3000);
  }
}

async function run() {
  if (values.help) return console.log(usage);
  if (values['check-only'] && values['dry-run']) throw new Error('Use --check-only or --dry-run, not both.');
  const screenshots = await loadScreenshots();
  for (const { file, width, height, bytes } of screenshots)
    console.log(`${file}: ${width}x${height}, ${(bytes.length / 1e6).toFixed(1)} MB, no alpha`);
  console.log(`Validated ${screenshots.length} screenshots.`);
  if (values['check-only']) return;

  const { api, list } = await createClient();
  let app;
  if (values['app-id']) {
    app = (await api(`/v1/apps/${values['app-id']}`)).data;
  } else {
    const apps = (await list(`/v1/apps?filter[bundleId]=${bundleId}&limit=200`)).data;
    app = apps.find((item) => item.attributes.bundleId === bundleId);
    if (!app) throw new Error(`No app with bundle ID ${bundleId}. Use --app-id.`);
  }
  const { primaryLocale } = app.attributes;
  const versions = (await list(`/v1/apps/${app.id}/appStoreVersions?filter[platform]=MAC_OS&limit=200`)).data;
  const candidates = versions.filter(
    ({ attributes: a }) =>
      editableStates.has(versionState(a)) && (!values.version || a.versionString === values.version),
  );
  if (candidates.length !== 1)
    throw new Error(`Found ${candidates.length} editable macOS versions. Create one or use --version.`);
  const version = candidates[0];
  const localizations = (
    await list(`/v1/appStoreVersions/${version.id}/appStoreVersionLocalizations?limit=200`)
  ).data;
  const localization = localizations.find((item) => item.attributes.locale === primaryLocale);
  if (!localization) throw new Error(`The version has no ${primaryLocale} localization. Upload the texts first.`);

  const { group, limit, specs } = await findTarget(api, screenshots[0]);
  if (limit && screenshots.length > limit) throw new Error(`${group} accepts only ${limit} screenshots.`);
  console.log(
    `Target: app ${app.id}, macOS ${version.attributes.versionString}, primary language ${primaryLocale}, ${group}.`,
  );

  // The API returns no checksum, so the file name and byte size identify an uploaded file.
  const isFile = (image, { file, bytes }) =>
    image?.attributes.fileName === file && image.attributes.fileSize === bytes.length;
  const describe = ({ id, state, image }) =>
    `${image?.attributes.fileName ?? 'unknown image'}, ${image?.attributes.fileSize} bytes (${state}, placement ${id})`;
  const show = (placements) =>
    console.log(`Screenshots in ${primaryLocale} now:\n${placements.map((item) => `  ${describe(item)}`).join('\n')}`);
  const inOrder = (placements) =>
    placements.length === screenshots.length &&
    placements.every(({ image }, index) => isFile(image, screenshots[index]));

  for (const other of localizations.filter((item) => item !== localization)) {
    const found = await readPlacements(list, other.id, group);
    if (found.length)
      console.log(`Note: ${other.attributes.locale} has its own screenshots: ${found.map(describe).join(', ')}`);
  }
  const existing = await readPlacements(list, localization.id, group);
  if (existing.length) show(existing);
  if (inOrder(existing)) return console.log('App Store Connect already has these screenshots in this order.');

  const { data: library } = await api(`/v1/apps/${app.id}/assetLibrary`);
  const { data: images } = await list(
    `/v1/appAssetLibraries/${library.id}/images?filter[category]=${category}&limit=200`,
  );
  const targets = screenshots.map((screenshot) => ({
    ...screenshot,
    placement: existing.find(({ image }) => isFile(image, screenshot)),
    image: images.find(
      (image) =>
        isFile(image, screenshot) && !['AWAITING_UPLOAD', 'FAILED', 'ARCHIVED'].includes(image.attributes.state),
    ),
  }));
  for (const { file, placement, image } of targets)
    console.log(`${placement ? 'Keep' : image ? 'Place uploaded image' : 'Upload and place'}: ${file}`);
  const extra = existing.filter((item) => !targets.some(({ placement }) => placement === item));
  for (const item of extra) console.log(`Remove from the version: ${describe(item)}`);
  if (extra.length && !values.replace) {
    if (!values['dry-run'])
      throw new Error('Nothing was written. Use --replace to remove the screenshots that are not in this set.');
    console.log('The real run needs --replace.');
  }
  if (limit && existing.length + targets.filter(({ placement }) => !placement).length > limit)
    throw new Error(`${group} accepts only ${limit} screenshots. Remove some in App Store Connect first.`);
  if (versionState(version.attributes) === 'READY_FOR_REVIEW') {
    const locked = 'Apple locks screenshots while the version is Ready for Review. Remove it from the submission first.';
    if (!values['dry-run']) throw new Error(`Nothing was written. ${locked}`);
    console.log(locked);
  }
  if (values['dry-run']) return console.log('Dry run: nothing was written.');

  const placementIds = await Promise.all(
    targets.map(async (target) => {
      if (target.placement) return target.placement.id;
      const imageId = target.image?.id ?? (await uploadImage(api, library.id, target));
      await waitForImage(api, imageId, target, specs);
      const { data: placement } = await api('/v1/appAssetLibraryPlacements', 'POST', {
        data: {
          type: 'appAssetLibraryPlacements',
          attributes: { placementType, placementGroup: group },
          relationships: {
            image: { data: { type: 'appAssetLibraryImages', id: imageId } },
            appStoreVersionLocalization: {
              data: { type: 'appStoreVersionLocalizations', id: localization.id },
            },
          },
        },
      });
      console.log(`Placed ${target.file}.`);
      return placement.id;
    }),
  );
  // Remove old screenshots only after the new ones are in place, so a failed run leaves no gap.
  for (const { id } of extra) await api(`/v1/appAssetLibraryPlacements/${id}`, 'DELETE');
  await api('/v1/appAssetLibraryPlacementOrderingRequests', 'POST', {
    data: {
      type: 'appAssetLibraryPlacementOrderingRequests',
      attributes: { placementGroup: group },
      relationships: {
        orderedPlacements: {
          data: placementIds.map((id) => ({ type: 'appAssetLibraryPlacements', id })),
        },
        appStoreVersionLocalization: { data: { type: 'appStoreVersionLocalizations', id: localization.id } },
      },
    },
  });

  const verified = await readPlacements(list, localization.id, group);
  show(verified);
  if (!inOrder(verified) || verified.some(({ state }) => state === 'FAILED'))
    throw new Error('Verification failed: the screenshots or their order do not match.');
  console.log(`Uploaded and verified ${verified.length} screenshots. The app was not submitted for review.`);
}

try {
  await run();
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
