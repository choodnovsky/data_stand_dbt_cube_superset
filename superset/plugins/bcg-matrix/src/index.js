/*
  BCG matrix — динамический плагин Superset (FEATURE_FLAGS["DYNAMIC_PLUGINS"]).

  Superset загружает файл через import(bundle_url) и перед этим кладёт свои модули в window['__superset__/<имя>']:
  React, @superset-ui/core, @superset-ui/chart-controls. Плагин берёт их оттуда, а не из npm, — иначе
  в странице было бы два React и два реестра чартов. Сам ECharts — свой, в модульной сборке.

  Чарт: пузырьки категорий, X — относительная доля, Y — рост, размер — выручка, цвет — квадрант.
  Пороги — линии: доля — настройка чарта, рост — метрика датасета (рост магазина), поэтому после
  обновления данных порог сдвигается сам. Ориентация классическая: высокая доля слева.
*/
import * as echarts from 'echarts/core';
import { ScatterChart } from 'echarts/charts';
import {
  GridComponent, LegendComponent, MarkAreaComponent, MarkLineComponent, TooltipComponent,
} from 'echarts/components';
import { LabelLayout } from 'echarts/features';
import { CanvasRenderer } from 'echarts/renderers';

echarts.use([ScatterChart, GridComponent, LegendComponent, MarkAreaComponent, MarkLineComponent,
  TooltipComponent, LabelLayout, CanvasRenderer]);

const shared = (name) => window[`__superset__/${name}`];
const reactModule = shared('react');
const React = reactModule.default || reactModule;
const core = shared('@superset-ui/core');
const controls = shared('@superset-ui/chart-controls');

const KEY = 'bcg_matrix';
// квадрант → угол, где стоит его подпись: high/low share × high/low growth
const QUADRANTS = [
  { name: 'Star', highShare: true, highGrowth: true },
  { name: 'Question mark', highShare: false, highGrowth: true },
  { name: 'Cash cow', highShare: true, highGrowth: false },
  { name: 'Dog', highShare: false, highGrowth: false },
];

// ---------- запрос: строка = сущность (категория), метрики — оси, размер и порог роста ----------
function buildQuery(formData) {
  const { entity, series, x, y, size, y_threshold: yThreshold } = formData;
  return core.buildQueryContext(formData, (base) => [{
    ...base,
    columns: [entity, series].filter(Boolean),
    metrics: [x, y, size, yThreshold].filter(Boolean),
    orderby: size ? [[size, false]] : [],
  }]);
}

// ---------- данные → опции ECharts ----------
function transformProps(chartProps) {
  const { width, height, queriesData, theme = {} } = chartProps;
  const fd = chartProps.rawFormData;
  const rows = (queriesData[0] && queriesData[0].data) || [];
  const label = (m) => (m ? core.getMetricLabel(m) : null);
  const [xKey, yKey, sizeKey, thrKey] = [fd.x, fd.y, fd.size, fd.y_threshold].map(label);
  const verbose = (k) => ((chartProps.datasource || {}).verboseMap || {})[k] || k;  // подписи метрик датасета
  const fmtX = core.getNumberFormatter(fd.x_format);
  const fmtY = core.getNumberFormatter(fd.y_format);
  const fmtSize = core.getNumberFormatter(fd.size_format);
  const colorFn = core.CategoricalColorNamespace.getScale(fd.color_scheme);
  const textColor = theme.colorText || '#d9d9d9';
  const lineColor = theme.colorTextSecondary || '#8c8c8c';
  const splitColor = theme.colorSplit || 'rgba(255, 255, 255, 0.08)';

  const logX = Boolean(fd.log_x);
  const xThr = parseFloat(fd.x_threshold);
  const points = rows.filter((r) => r[xKey] != null && r[yKey] != null && (!logX || r[xKey] > 0));
  const yThr = thrKey && points.length ? points[0][thrKey] : null;

  // Лог-шкала — линейная ось по log2(x) с подписями 2^v: у оси type 'log' с явными границами ECharts
  // обрезает внутренний диапазон, и области квадрантов не доходят до края. Шаг 1 = доля вдвое меньше.
  const px = logX ? Math.log2 : (v) => v;
  const fromPx = logX ? (v) => 2 ** v : (v) => v;
  // границы осей задаются явно: по ним строятся области квадрантов
  const xs = points.map((r) => px(r[xKey])).concat(Number.isFinite(xThr) ? [px(xThr)] : []);
  const ys = points.map((r) => r[yKey]).concat(yThr != null ? [yThr] : []);
  const [xLo, xHi] = [Math.min(...xs), Math.max(...xs)];
  const [yLo, yHi] = [Math.min(...ys), Math.max(...ys)];
  // деления оси идут от её минимума: у лог-шкалы минимум — целая степень двойки, деления — 1, 0.5, 0.25…
  const [xMin, xMax] = logX ? [Math.floor(xLo - 0.2), xHi + 0.35] : [Math.min(0, xLo), xHi + (xHi - xLo || 1) * 0.1];
  const yPad = (yHi - yLo || Math.abs(yHi) || 1) * 0.15;
  const [yMin, yMax] = [yLo - yPad, yHi + yPad];

  const maxSize = Math.max(...points.map((r) => r[sizeKey] || 0), 1);
  const maxBubble = parseFloat(fd.max_bubble_size) || 40;
  const bubble = (v) => 6 + Math.sqrt((v || 0) / maxSize) * (maxBubble - 6);

  const groups = new Map();
  points.forEach((r) => {
    const name = fd.series ? String(r[fd.series]) : '';
    if (!groups.has(name)) groups.set(name, []);
    groups.get(name).push([px(r[xKey]), r[yKey], r[sizeKey], String(r[fd.entity]), name, r[xKey]]);
  });

  const series = [...groups].map(([name, data]) => ({
    name,
    type: 'scatter',
    data,
    itemStyle: { color: colorFn(name, fd.slice_id), opacity: 0.75 },
    symbolSize: (d) => bubble(d[2]),
    label: {
      show: Boolean(fd.show_labels), position: 'right', formatter: (p) => p.data[3],
      color: textColor, fontSize: 10,
    },
    labelLayout: { hideOverlap: true },
    emphasis: { focus: 'self', label: { show: true } },
  }));

  // квадранты и пороги — на отдельной пустой серии: не зависят от легенды
  const inverse = Boolean(fd.x_inverse);
  const corner = (q) => {
    const left = q.highShare === inverse;
    return `inside${q.highGrowth ? 'Top' : 'Bottom'}${left ? 'Left' : 'Right'}`;
  };
  const areas = Number.isFinite(xThr) && yThr != null ? QUADRANTS.map((q) => [
    {
      name: q.name,
      xAxis: q.highShare ? px(xThr) : xMin,
      yAxis: q.highGrowth ? yThr : yMin,
      itemStyle: { color: colorFn(q.name, fd.slice_id), opacity: 0.07 },
      label: { position: corner(q), color: colorFn(q.name, fd.slice_id), fontSize: 14, fontWeight: 600 },
    },
    { xAxis: q.highShare ? xMax : px(xThr), yAxis: q.highGrowth ? yMax : yThr },
  ]) : [];
  const lines = [];
  if (Number.isFinite(xThr)) lines.push({ xAxis: px(xThr), label: { formatter: `${fmtX(xThr)}` } });
  if (yThr != null) {
    // подпись — у правого края, подальше от подписей оси Y
    const position = inverse ? 'insideStartTop' : 'insideEndTop';
    lines.push({ yAxis: yThr, label: { formatter: `${fmtY(yThr)}`, position } });
  }
  series.push({
    name: '__thresholds',
    type: 'scatter',
    data: [],
    silent: true,
    markArea: { silent: true, data: areas },
    markLine: {
      silent: true, symbol: 'none', data: lines,
      lineStyle: { type: 'dashed', color: lineColor, width: 1 },
      label: { color: lineColor, fontSize: 11 },
    },
  });

  const axis = (name, extra) => ({
    name,
    nameLocation: 'middle',
    nameTextStyle: { color: textColor },
    axisLabel: { color: textColor },
    axisLine: { lineStyle: { color: lineColor } },
    splitLine: { lineStyle: { color: splitColor } },
    ...extra,
  });

  const echartOptions = {
    textStyle: { fontFamily: theme.fontFamily },
    legend: {
      top: 0, data: [...groups.keys()], textStyle: { color: textColor }, type: 'scroll',
    },
    grid: { left: 70, right: 40, top: 40, bottom: 55 },
    tooltip: {
      trigger: 'item',
      formatter: (p) => (p.seriesName === '__thresholds' ? '' : [
        `<b>${p.data[3]}</b> — ${p.data[4]}`,
        `${verbose(xKey)}: ${fmtX(p.data[5])}`,
        `${verbose(yKey)}: ${fmtY(p.data[1])}`,
        `${verbose(sizeKey)}: ${fmtSize(p.data[2])}`,
      ].join('<br/>')),
    },
    xAxis: axis(fd.x_axis_label || verbose(xKey), {
      type: 'value', min: xMin, max: xMax, inverse, nameGap: 30, interval: logX ? 1 : undefined,
      axisLabel: {
        color: textColor, formatter: (v) => fmtX(fromPx(v)), showMinLabel: false, showMaxLabel: false,
      },
    }),
    yAxis: axis(fd.y_axis_label || verbose(yKey), {
      type: 'value', min: yMin, max: yMax, nameGap: 50,
      axisLabel: { color: textColor, formatter: (v) => fmtY(v) },
    }),
    series,
  };
  return { width, height, echartOptions };
}

// ---------- компонент: один экземпляр ECharts на чарт ----------
function BcgMatrix({ width, height, echartOptions }) {
  const el = React.useRef(null);
  const chart = React.useRef(null);
  React.useEffect(() => {
    chart.current = echarts.init(el.current);
    return () => chart.current.dispose();
  }, []);
  React.useEffect(() => { chart.current.resize({ width, height }); }, [width, height]);
  React.useEffect(() => { chart.current.setOption(echartOptions, true); }, [echartOptions]);
  return React.createElement('div', { ref: el, style: { width, height } });
}

// ---------- панель настроек в Explore ----------
const format = (labelText, def) => ({
  type: 'SelectControl', freeForm: true, label: labelText, default: def, renderTrigger: true,
  choices: controls.D3_FORMAT_OPTIONS, description: controls.D3_FORMAT_DOCS,
});
const option = (name, config) => ({ name, config: { renderTrigger: true, ...config } });

const controlPanel = {
  controlPanelSections: [
    {
      label: 'Query',
      expanded: true,
      controlSetRows: [
        ['entity'],
        ['series'],
        [{ name: 'x', config: { ...controls.sharedControls.x, label: 'X axis: relative share' } }],
        [{ name: 'y', config: { ...controls.sharedControls.y, label: 'Y axis: growth' } }],
        ['size'],
        [{
          name: 'y_threshold',
          config: {
            ...controls.sharedControls.metric, label: 'Growth threshold', validators: [],
            description: 'Metric with the threshold of high growth (the same in every row)',
          },
        }],
        ['adhoc_filters'],
        ['row_limit'],
      ],
    },
    {
      label: 'Chart Options',
      expanded: true,
      controlSetRows: [
        ['color_scheme'],
        [option('x_threshold', { type: 'TextControl', isFloat: true, default: 0.5, label: 'Share threshold' })],
        [
          option('log_x', { type: 'CheckboxControl', default: true, label: 'Logarithmic X axis' }),
          option('x_inverse', { type: 'CheckboxControl', default: true, label: 'High share on the left' }),
        ],
        [
          option('show_labels', { type: 'CheckboxControl', default: true, label: 'Show labels' }),
          option('max_bubble_size', {
            type: 'SelectControl', freeForm: true, default: '40', label: 'Max bubble size',
            choices: ['20', '30', '40', '50', '60'].map((v) => [v, v]),
          }),
        ],
        [
          option('x_axis_label', { type: 'TextControl', default: '', label: 'X axis label' }),
          option('y_axis_label', { type: 'TextControl', default: '', label: 'Y axis label' }),
        ],
        [option('x_format', format('X format', '.2f')), option('y_format', format('Y format', '.1%'))],
        [option('size_format', format('Size format', 'SMART_NUMBER'))],
      ],
    },
  ],
};

const thumbnail = `data:image/svg+xml;utf8,${encodeURIComponent(
  '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 70"><rect width="100" height="70" fill="#1C1C24"/>'
  + '<path d="M50 5V65M5 35H95" stroke="#888" stroke-dasharray="4 3"/>'
  + '<circle cx="28" cy="20" r="9" fill="#FCC700"/><circle cx="72" cy="22" r="6" fill="#1FA8C9"/>'
  + '<circle cx="26" cy="50" r="11" fill="#5AC189"/><circle cx="74" cy="52" r="5" fill="#A8A8A8"/></svg>',
)}`;

class BcgMatrixPlugin extends core.ChartPlugin {
  constructor() {
    super({
      buildQuery,
      controlPanel,
      transformProps,
      loadChart: () => Promise.resolve(BcgMatrix),
      metadata: new core.ChartMetadata({
        name: 'BCG Matrix',
        description: 'Growth-share matrix: relative share vs growth, quadrants with threshold lines.',
        category: 'Correlation',
        tags: ['Scatter', 'ECharts'],
        thumbnail,
      }),
    });
  }
}

new BcgMatrixPlugin().configure({ key: KEY }).register();
