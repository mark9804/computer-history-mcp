import * as React from 'react';
import type { HistoryLayoutNode, HistoryLayoutPage } from '../../shared/api-types.ts';
import { formatTime } from '../format.ts';
import type { MessageKey, Translate } from '../i18n.ts';
import {
  ZOOM_STEPS,
  findBoxesAtPoint,
  formatRelativeBounds,
  formatRoleShort,
  matchesLayoutFilter,
  nextZoomStep,
  previewText,
  projectLayoutVisual,
  type LayoutViewMode,
  type RoleFilterValue,
  type UnpositionedLayoutNode,
  type VisualLayoutBox,
  type VisualRoleCategory,
} from '../layout-visual.ts';
import { Button, Input, SegmentedControl } from '../ui.tsx';

const ROLE_FILTER_KEYS: { value: RoleFilterValue; key: MessageKey }[] = [
  { value: 'all', key: 'layoutRoleAll' },
  { value: 'input', key: 'layoutRoleInput' },
  { value: 'action', key: 'layoutRoleAction' },
  { value: 'text', key: 'layoutRoleText' },
  { value: 'container', key: 'layoutRoleContainer' },
  { value: 'other', key: 'layoutRoleOther' },
];

const ROLE_LABEL_KEY: Record<VisualRoleCategory, MessageKey> = {
  input: 'layoutRoleInput',
  action: 'layoutRoleAction',
  text: 'layoutRoleText',
  container: 'layoutRoleContainer',
  other: 'layoutRoleOther',
};

type SelectedEntry =
  | { kind: 'box'; box: VisualLayoutBox }
  | { kind: 'unpositioned'; entry: UnpositionedLayoutNode };

type LayoutInspectorProps = {
  page: HistoryLayoutPage;
  viewMode: LayoutViewMode;
  onViewModeChange: (mode: LayoutViewMode) => void;
  busy: boolean;
  t: Translate;
  onLoadMore?: (() => void) | undefined;
};

export function LayoutInspector({
  page,
  viewMode,
  onViewModeChange,
  busy,
  t,
  onLoadMore,
}: LayoutInspectorProps) {
  const projection = React.useMemo(() => projectLayoutVisual(page), [page]);

  const [query, setQuery] = React.useState('');
  const [roleCategory, setRoleCategory] = React.useState<RoleFilterValue>('all');
  const [hideEmptyContainers, setHideEmptyContainers] = React.useState(false);
  const [zoomMode, setZoomMode] = React.useState<'fit' | number>('fit');
  const [selectedKey, setSelectedKey] = React.useState<string | null>(projection.defaultSelectedKey);
  const [hoveredKey, setHoveredKey] = React.useState<string | null>(null);
  const [hitStackKeys, setHitStackKeys] = React.useState<string[]>([]);

  const stageRef = React.useRef<HTMLDivElement | null>(null);

  const filterOptions = React.useMemo(
    () => ({ query, roleCategory, hideEmptyContainers }),
    [query, roleCategory, hideEmptyContainers],
  );

  const visibleBoxes = React.useMemo(
    () =>
      projection.boxes.filter((box) =>
        matchesLayoutFilter(box.node, box.category, box.focused, filterOptions),
      ),
    [projection.boxes, filterOptions],
  );

  const visibleUnpositioned = React.useMemo(
    () =>
      projection.unpositionedNodes.filter((item) =>
        matchesLayoutFilter(item.node, item.category, item.focused, filterOptions),
      ),
    [projection.unpositionedNodes, filterOptions],
  );

  const visibleListRows = React.useMemo(
    () =>
      projection.orderedNodes.filter((row) =>
        matchesLayoutFilter(row.node, row.category, row.focused, filterOptions),
      ),
    [projection.orderedNodes, filterOptions],
  );

  const visibleBoxByKey = React.useMemo(() => {
    const map = new Map<string, VisualLayoutBox>();
    for (const box of visibleBoxes) {
      map.set(box.key, box);
    }
    return map;
  }, [visibleBoxes]);

  const entryByKey = React.useMemo(() => {
    const map = new Map<string, SelectedEntry>();
    for (const box of projection.boxes) {
      map.set(box.key, { kind: 'box', box });
    }
    for (const item of projection.unpositionedNodes) {
      map.set(item.key, { kind: 'unpositioned', entry: item });
    }
    return map;
  }, [projection]);

  const selectedEntry = selectedKey !== null ? entryByKey.get(selectedKey) ?? null : null;
  const activeEntry =
    selectedEntry ?? (hoveredKey !== null ? entryByKey.get(hoveredKey) ?? null : null);

  const hitStackBoxes = React.useMemo(
    () =>
      hitStackKeys
        .map((key) => visibleBoxByKey.get(key))
        .filter((box): box is VisualLayoutBox => box !== undefined),
    [hitStackKeys, visibleBoxByKey],
  );

  const focusedOverlays = React.useMemo(
    () => visibleBoxes.filter((box) => box.focused),
    [visibleBoxes],
  );
  const hoveredOverlay =
    hoveredKey !== null && hoveredKey !== selectedKey ? visibleBoxByKey.get(hoveredKey) : undefined;
  const selectedOverlay = selectedKey !== null ? visibleBoxByKey.get(selectedKey) : undefined;

  const clearSelection = () => {
    setSelectedKey(null);
    setHitStackKeys([]);
  };

  const handleBoxClick = (box: VisualLayoutBox, e: React.MouseEvent<HTMLButtonElement>) => {
    setSelectedKey(box.key);
    let vx: number | null = null;
    let vy: number | null = null;

    if (e.detail === 0) {
      // Keyboard activation (Enter/Space) reports clientX=0, clientY=0; probe the visible center.
      vx = box.displayRect.x + box.displayRect.width / 2;
      vy = box.displayRect.y + box.displayRect.height / 2;
    } else {
      const stageEl = stageRef.current;
      if (stageEl && projection.viewport.width > 0 && projection.viewport.height > 0) {
        const rect = stageEl.getBoundingClientRect();
        const innerW = stageEl.clientWidth || rect.width;
        const innerH = stageEl.clientHeight || rect.height;
        if (innerW > 0 && innerH > 0) {
          const innerLeft = rect.left + stageEl.clientLeft;
          const innerTop = rect.top + stageEl.clientTop;
          vx = projection.viewport.x + ((e.clientX - innerLeft) / innerW) * projection.viewport.width;
          vy = projection.viewport.y + ((e.clientY - innerTop) / innerH) * projection.viewport.height;
        }
      }
    }

    if (vx !== null && vy !== null) {
      const hits = findBoxesAtPoint(visibleBoxes, vx, vy);
      if (!hits.some((item) => item.key === box.key)) {
        hits.unshift(box);
      }
      setHitStackKeys(hits.length > 1 ? hits.map((item) => item.key) : []);
      return;
    }
    setHitStackKeys([]);
  };

  const stepZoom = (direction: -1 | 1) => {
    const stageEl = stageRef.current;
    const fitScale =
      stageEl && stageEl.clientWidth > 0 && projection.viewport.width > 0
        ? stageEl.clientWidth / projection.viewport.width
        : 1;
    setZoomMode(nextZoomStep(zoomMode, direction, fitScale));
  };

  const minZoomReached = zoomMode !== 'fit' && zoomMode <= ZOOM_STEPS[0];
  const maxZoomReached = zoomMode !== 'fit' && zoomMode >= ZOOM_STEPS[ZOOM_STEPS.length - 1]!;

  const hasCanvasGeometry = projection.viewport.width > 0 && projection.viewport.height > 0 && projection.boxes.length > 0;
  const aspectRatio = hasCanvasGeometry ? projection.viewport.width / projection.viewport.height : 16 / 10;

  // Stage sizing: in 'fit' mode, scale smoothly to container width while capping
  // height at 560px so tall portrait or ultra-wide windows stay readable.
  const stageStyle: React.CSSProperties =
    zoomMode === 'fit'
      ? {
          width: `min(100%, ${Math.round(560 * aspectRatio)}px)`,
          aspectRatio: `${projection.viewport.width} / ${projection.viewport.height}`,
        }
      : {
          width: `${Math.round(projection.viewport.width * zoomMode)}px`,
          height: `${Math.round(projection.viewport.height * zoomMode)}px`,
        };

  const renderNodeDetail = (entry: SelectedEntry) => {
    const node: HistoryLayoutNode = entry.kind === 'box' ? entry.box.node : entry.entry.node;
    const category = entry.kind === 'box' ? entry.box.category : entry.entry.category;
    const focused = entry.kind === 'box' ? entry.box.focused : entry.entry.focused;
    const relative =
      entry.kind === 'box' ? formatRelativeBounds(entry.box.rect, projection.windowFrame) : null;

    return (
      <div>
        <div className="chmcp-layout-detail-badges">
          <span className="chmcp-role-tag" data-role-cat={category}>
            {t(ROLE_LABEL_KEY[category])}
          </span>
          <span className="chmcp-badge chmcp-mono">{node.role}</span>
          <span className="chmcp-badge chmcp-mono">{node.roleSource}</span>
          {focused ? (
            <span className="chmcp-badge chmcp-badge--brand">{t('layoutDetailFocused')}</span>
          ) : null}
          {entry.kind === 'box' && entry.box.isOutsideWindow ? (
            <span className="chmcp-badge chmcp-badge--warn">{t('layoutDetailOutsideWindow')}</span>
          ) : null}
          {entry.kind === 'unpositioned' && entry.entry.reason === 'offscreen' ? (
            <span className="chmcp-badge chmcp-badge--warn">{t('layoutReasonOffscreen')}</span>
          ) : null}
          {selectedEntry !== null ? (
            <button
              type="button"
              className="chmcp-layout-clear-btn"
              onClick={clearSelection}
            >
              {t('layoutDetailClearSelection')}
            </button>
          ) : null}
        </div>

        <dl className="chmcp-layout-dl">
          <div>
            <dt>{t('layoutDetailId')}</dt>
            <dd className="chmcp-mono">
              {node.id}
              {node.textOffset > 0 ? ` (${t('layoutDetailOffset')} ${node.textOffset})` : ''}
            </dd>
          </div>

          <div>
            <dt>{t('layoutDetailBounds')}</dt>
            <dd className="chmcp-mono">
              {node.bounds
                ? `x=${node.bounds[0]}, y=${node.bounds[1]}, w=${node.bounds[2]}, h=${node.bounds[3]}`
                : '-'}
            </dd>
          </div>

          {relative ? (
            <div>
              <dt>{t('layoutDetailRelative')}</dt>
              <dd className="chmcp-mono">{relative}</dd>
            </div>
          ) : null}

          <div>
            <dt>{t('layoutDetailObserved')}</dt>
            <dd className="chmcp-mono">{formatTime(node.observedAtMs)}</dd>
          </div>
        </dl>

        <div className="chmcp-layout-detail-text">
          <div className="chmcp-layout-detail-text-head">
            <span className="chmcp-label">{t('layoutDetailText')}</span>
            {node.textLength !== null ? (
              <span className="chmcp-muted chmcp-mono">
                {node.textLength} {t('layoutDetailChars')}
                {node.textTruncated ? ` (${t('layoutDetailTextTruncated')})` : ''}
              </span>
            ) : null}
          </div>
          <pre className="chmcp-pre chmcp-layout-detail-pre">
            {node.text && node.text.length > 0 ? node.text : t('noTextBody')}
          </pre>
        </div>

        {hitStackBoxes.length > 1 ? (
          <div className="chmcp-layout-overlap">
            <div className="chmcp-label">
              {t('layoutOverlappingTitle')} ({hitStackBoxes.length})
            </div>
            <div className="chmcp-layout-overlap-list">
              {hitStackBoxes.map((hit) => (
                <button
                  key={hit.key}
                  type="button"
                  className="chmcp-layout-overlap-item"
                  data-selected={selectedKey === hit.key ? '' : undefined}
                  aria-pressed={selectedKey === hit.key}
                  onClick={() => setSelectedKey(hit.key)}
                >
                  <span className="chmcp-role-dot" data-role-cat={hit.category} aria-hidden="true" />
                  <span className="chmcp-mono">{formatRoleShort(hit.node.role)}</span>
                  <span className="chmcp-layout-overlap-text">
                    {previewText(hit.node.text, 120) || hit.node.id}
                  </span>
                </button>
              ))}
            </div>
          </div>
        ) : null}
      </div>
    );
  };

  return (
    <div
      className="chmcp-layout-root"
      onKeyDown={(e) => {
        if (e.key === 'Escape' && selectedKey !== null) {
          clearSelection();
        }
      }}
    >
      <div className="chmcp-layout-head">
        <div className="chmcp-layout-meta">
          <code className="chmcp-mono">{page.applicationId}</code>
          {projection.windowFrame ? (
            <span className="chmcp-badge chmcp-mono">
              {t('layoutWindowSize')}: {projection.windowFrame.width} x {projection.windowFrame.height}
            </span>
          ) : null}
          <span className="chmcp-badge chmcp-mono">
            {t('layoutNodesCount')}: {projection.uniqueNodeCount}/{page.projection.matchedNodes}
            {page.projection.defaultFilteredNodes > 0
              ? ` (${t('layoutNodesTotal')} ${page.projection.totalNodes})`
              : ''}
          </span>
          {projection.missingBoundsCount > 0 ? (
            <span className="chmcp-badge chmcp-badge--warn">
              {t('layoutMissingGeomCount')}: {projection.missingBoundsCount}
            </span>
          ) : null}
          {page.truncated ? (
            <span className="chmcp-badge chmcp-badge--warn">{t('layoutTruncatedBadge')}</span>
          ) : null}
          {page.hasMore && page.nextCursor && onLoadMore ? (
            <Button disabled={busy} onClick={onLoadMore}>
              {t('layoutLoadMore')}
            </Button>
          ) : null}
        </div>

        <SegmentedControl
          value={viewMode}
          onChange={onViewModeChange}
          ariaLabel={t('layoutViewModeAria')}
          options={[
            { value: 'list', label: t('layoutViewList') },
            { value: 'visual', label: t('layoutViewVisual') },
          ]}
        />
      </div>

      <div className="chmcp-layout-controls">
        <div className="chmcp-layout-filter-input">
          <Input
            value={query}
            onChange={(e) => setQuery(e.target.value)}
            placeholder={t('layoutFilterPlaceholder')}
            aria-label={t('layoutFilterPlaceholder')}
          />
        </div>

        <div className="chmcp-layout-role-pills" role="group" aria-label={t('layoutDetailRole')}>
          {ROLE_FILTER_KEYS.map((item) => {
            const count =
              item.value === 'all' ? page.nodes.length : projection.roleCounts[item.value];
            if (item.value !== 'all' && count === 0) return null;
            const active = roleCategory === item.value;
            return (
              <button
                key={item.value}
                type="button"
                className="chmcp-filter-pill"
                data-active={active ? '' : undefined}
                aria-pressed={active}
                onClick={() => setRoleCategory(item.value)}
              >
                {item.value !== 'all' ? (
                  <span className="chmcp-role-dot" data-role-cat={item.value} aria-hidden="true" />
                ) : null}
                <span>{t(item.key)}</span>
                <span className="chmcp-filter-pill-count">{count}</span>
              </button>
            );
          })}
        </div>

        {projection.hasEmptyContainers ? (
          <label className="chmcp-layout-check-inline">
            <input
              type="checkbox"
              checked={hideEmptyContainers}
              onChange={(e) => setHideEmptyContainers(e.target.checked)}
            />
            <span>{t('layoutHideEmptyContainers')}</span>
          </label>
        ) : null}

        {viewMode === 'visual' && hasCanvasGeometry ? (
          <div className="chmcp-layout-zoom">
            <Button
              disabled={minZoomReached}
              onClick={() => stepZoom(-1)}
              aria-label={t('layoutZoomOut')}
            >
              -
            </Button>
            <Button
              variant={zoomMode === 'fit' ? 'primary' : 'default'}
              onClick={() => setZoomMode('fit')}
            >
              {zoomMode === 'fit' ? t('layoutZoomFit') : `${Math.round(zoomMode * 100)}%`}
            </Button>
            <Button
              disabled={maxZoomReached}
              onClick={() => stepZoom(1)}
              aria-label={t('layoutZoomIn')}
            >
              +
            </Button>
          </div>
        ) : null}
      </div>

      {viewMode === 'list' ? (
        <div className="chmcp-table-wrap">
          <table className="chmcp-table">
            <thead>
              <tr>
                <th>{t('layoutDetailId')}</th>
                <th>{t('layoutDetailRole')}</th>
                <th>{t('layoutDetailBounds')}</th>
                <th>{t('layoutDetailText')}</th>
              </tr>
            </thead>
            <tbody>
              {visibleListRows.map(({ key, node, category, focused }) => {
                const cellText = previewText(node.text, 240);
                return (
                  <tr
                    key={key}
                    className="chmcp-table-row--selectable"
                    data-selected={selectedKey === key ? '' : undefined}
                    onClick={() => {
                      setSelectedKey(key);
                      setHitStackKeys([]);
                    }}
                  >
                    <td className="chmcp-mono">
                      <button
                        type="button"
                        className="chmcp-table-select-btn chmcp-mono"
                        aria-pressed={selectedKey === key}
                        onClick={(e) => {
                          e.stopPropagation();
                          setSelectedKey(key);
                          setHitStackKeys([]);
                        }}
                      >
                        {node.id}
                        {focused ? ' *' : ''}
                      </button>
                      {node.textOffset > 0 ? (
                        <span className="chmcp-badge chmcp-mono chmcp-layout-offset-tag">
                          +{node.textOffset}
                        </span>
                      ) : null}
                    </td>
                    <td className="chmcp-mono">
                      <span className="chmcp-role-dot" data-role-cat={category} aria-hidden="true" />{' '}
                      {node.role}
                    </td>
                    <td className="chmcp-mono">
                      {node.bounds ? `[${node.bounds.join(', ')}]` : '-'}
                    </td>
                    <td className="chmcp-layout-list-text">{cellText || t('noTextBody')}</td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      ) : (
        <div className="chmcp-layout-visual-workbench">
          <div className="chmcp-layout-canvas-col">
            {hasCanvasGeometry ? (
              <>
                <div className="chmcp-layout-viewport-scroll">
                  <div
                    ref={stageRef}
                    className="chmcp-layout-stage"
                    style={stageStyle}
                    onClick={(e) => {
                      if (e.target === stageRef.current) {
                        clearSelection();
                      }
                    }}
                  >
                    {projection.windowFramePct ? (
                      <div
                        className="chmcp-layout-window-frame"
                        style={{
                          left: `${projection.windowFramePct.leftPct}%`,
                          top: `${projection.windowFramePct.topPct}%`,
                          width: `${projection.windowFramePct.widthPct}%`,
                          height: `${projection.windowFramePct.heightPct}%`,
                        }}
                        aria-hidden="true"
                      >
                        <span className="chmcp-layout-coord chmcp-layout-coord--tl chmcp-mono">
                          0,0
                        </span>
                        {projection.windowFrame ? (
                          <span className="chmcp-layout-coord chmcp-layout-coord--br chmcp-mono">
                            {projection.windowFrame.width}x{projection.windowFrame.height}
                          </span>
                        ) : null}
                      </div>
                    ) : null}

                    {visibleBoxes.map((box) => {
                      const isSelected = selectedKey === box.key;
                      const isHovered = hoveredKey === box.key;
                      const showLabel = box.widthPct >= 6 && box.heightPct >= 2.8;
                      const boxPreview = previewText(box.node.text, 120);
                      const showText = boxPreview.length > 0 && box.widthPct >= 5 && box.heightPct >= 2.2;
                      const tooltip = `${box.node.role} (${box.node.id}) [${box.rect.x}, ${box.rect.y}, ${box.rect.width}, ${box.rect.height}]${boxPreview ? ` - ${boxPreview}` : ''}`;

                      return (
                        <button
                          key={box.key}
                          type="button"
                          className="chmcp-layout-box"
                          data-role-cat={box.category}
                          data-focused={box.focused ? '' : undefined}
                          data-selected={isSelected ? '' : undefined}
                          data-hovered={isHovered ? '' : undefined}
                          data-outside={box.isOutsideWindow ? '' : undefined}
                          aria-pressed={isSelected}
                          style={{
                            left: `${box.leftPct}%`,
                            top: `${box.topPct}%`,
                            width: `${box.widthPct}%`,
                            height: `${box.heightPct}%`,
                          }}
                          title={tooltip}
                          aria-label={tooltip}
                          onMouseEnter={() => setHoveredKey(box.key)}
                          onMouseLeave={() =>
                            setHoveredKey((prev) => (prev === box.key ? null : prev))
                          }
                          onFocus={() => setHoveredKey(box.key)}
                          onBlur={() =>
                            setHoveredKey((prev) => (prev === box.key ? null : prev))
                          }
                          onClick={(e) => {
                            e.stopPropagation();
                            handleBoxClick(box, e);
                          }}
                        >
                          {showLabel ? (
                            <span className="chmcp-layout-box-role chmcp-mono">
                              {formatRoleShort(box.node.role)}
                            </span>
                          ) : null}
                          {showText ? (
                            <span className="chmcp-layout-box-text">{boxPreview}</span>
                          ) : null}
                        </button>
                      );
                    })}

                    {/* Non-interactive highlight rings stay visible above overlapping siblings without hijacking pointer hit-testing. */}
                    {focusedOverlays.map((box) => (
                      <div
                        key={`focus:${box.key}`}
                        className="chmcp-layout-highlight chmcp-layout-highlight--focused"
                        style={{
                          left: `${box.leftPct}%`,
                          top: `${box.topPct}%`,
                          width: `${box.widthPct}%`,
                          height: `${box.heightPct}%`,
                        }}
                        aria-hidden="true"
                      />
                    ))}

                    {hoveredOverlay ? (
                      <div
                        className="chmcp-layout-highlight chmcp-layout-highlight--hovered"
                        data-role-cat={hoveredOverlay.category}
                        style={{
                          left: `${hoveredOverlay.leftPct}%`,
                          top: `${hoveredOverlay.topPct}%`,
                          width: `${hoveredOverlay.widthPct}%`,
                          height: `${hoveredOverlay.heightPct}%`,
                        }}
                        aria-hidden="true"
                      />
                    ) : null}

                    {selectedOverlay ? (
                      <div
                        className="chmcp-layout-highlight chmcp-layout-highlight--selected"
                        style={{
                          left: `${selectedOverlay.leftPct}%`,
                          top: `${selectedOverlay.topPct}%`,
                          width: `${selectedOverlay.widthPct}%`,
                          height: `${selectedOverlay.heightPct}%`,
                        }}
                        aria-hidden="true"
                      />
                    ) : null}
                  </div>
                </div>

                <div className="chmcp-layout-legend">
                  <span className="chmcp-layout-legend-item">
                    <span className="chmcp-role-dot chmcp-role-dot--focused" aria-hidden="true" />
                    {t('layoutDetailFocused')}
                  </span>
                  {(['input', 'action', 'text', 'container', 'other'] as VisualRoleCategory[]).map(
                    (cat) => (
                      <span key={cat} className="chmcp-layout-legend-item">
                        <span className="chmcp-role-dot" data-role-cat={cat} aria-hidden="true" />
                        {t(ROLE_LABEL_KEY[cat])}
                      </span>
                    ),
                  )}
                </div>
              </>
            ) : (
              <div className="chmcp-empty">{t('layoutNoVisualGeometry')}</div>
            )}

            {visibleUnpositioned.length > 0 ? (
              <div className="chmcp-layout-unpositioned">
                <h3>
                  {t('layoutUnpositionedTitle')} ({visibleUnpositioned.length})
                </h3>
                <div className="chmcp-layout-overlap-list">
                  {visibleUnpositioned.map((item) => (
                    <button
                      key={item.key}
                      type="button"
                      className="chmcp-layout-overlap-item"
                      data-selected={selectedKey === item.key ? '' : undefined}
                      aria-pressed={selectedKey === item.key}
                      onClick={() => {
                        setSelectedKey(item.key);
                        setHitStackKeys([]);
                      }}
                    >
                      <span
                        className="chmcp-role-dot"
                        data-role-cat={item.category}
                        aria-hidden="true"
                      />
                      <span className="chmcp-mono">{formatRoleShort(item.node.role)}</span>
                      <span className="chmcp-mono chmcp-layout-overlap-id">{item.node.id}</span>
                      <span className="chmcp-badge chmcp-layout-reason-badge">
                        {item.reason === 'offscreen'
                          ? t('layoutReasonOffscreen')
                          : t('layoutReasonMissingBounds')}
                      </span>
                      <span className="chmcp-layout-overlap-text">
                        {previewText(item.node.text, 120) || t('noTextBody')}
                      </span>
                    </button>
                  ))}
                </div>
              </div>
            ) : null}
          </div>

          <aside className="chmcp-layout-detail-panel" aria-label={t('layoutDetailRegionAria')}>
            {activeEntry ? (
              renderNodeDetail(activeEntry)
            ) : (
              <p className="chmcp-muted">{t('layoutEmptySelection')}</p>
            )}
          </aside>
        </div>
      )}
    </div>
  );
}
