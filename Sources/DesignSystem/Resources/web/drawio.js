/* draw.io 只读预览。官方 viewer 与全部 stencil 随包分发，第一次打开图时才加载。
 * 不启用 lightbox / 编辑 / 远程资源，保留 shell 的 CSP（不放开 eval）。
 */
(() => {
  let loading = null;
  let generation = 0;
  let viewer = null;
  let disposals = [];

  function script(path) {
    return new Promise((resolve, reject) => {
      const element = document.createElement("script");
      element.src = path;
      element.onload = resolve;
      element.onerror = () => { element.remove(); reject(new Error("无法加载 draw.io 离线渲染资源")); };
      document.head.appendChild(element);
    });
  }

  function load() {
    if (!loading) {
      const base = new URL("vendor/drawio/", document.baseURI).href;
      window.DRAWIO_BASE_URL = base.replace(/\/$/, "");
      window.PROXY_URL = base + "proxy";
      window.STYLE_PATH = base + "styles";
      window.SHAPES_PATH = base + "shapes";
      window.STENCIL_PATH = base + "stencils";
      window.GRAPH_IMAGE_PATH = base + "img";
      window.DRAW_MATH_URL = base + "math";
      window.mxBasePath = base;
      window.mxImageBasePath = base + "images";
      window.mxLoadResources = false;
      window.mxLoadStylesheets = false;
      window.mxLanguage = "none";
      window.onDrawioViewerLoad = () => {};
      loading = script(base + "viewer-static.min.js").then(() => script(base + "stencils.min.js")).then(() => {
        mxStencilRegistry.allowEval = false;
        mxUtils.alert = () => {};
        // Viewer 自带的 resize observer 没有销毁入口；统一登记，切标签时释放。
        GraphViewer.addResizeListener = (element, fn) => {
          let frame = null;
          const observer = new ResizeObserver(() => {
            if (frame === null) frame = requestAnimationFrame(() => {
              frame = null;
              if (element.isConnected) fn();
            });
          });
          observer.observe(element);
          disposals.push(() => { observer.disconnect(); if (frame !== null) cancelAnimationFrame(frame); });
        };
      }).catch(error => { loading = null; throw error; });
    }
    return loading;
  }

  function clear() {
    generation++;
    disposals.forEach(dispose => dispose());
    disposals = [];
    if (viewer && viewer.graph) viewer.graph.destroy();
    viewer = null;
  }

  function errorMessage(host, message) {
    host.replaceChildren();
    const box = document.createElement("div");
    box.className = "drawio-error";
    box.textContent = "无法预览 draw.io 文件：" + message + "。可切到「源码」查看文件内容。";
    host.appendChild(box);
  }

  async function render(host, text) {
    const request = generation;
    host.textContent = "正在加载图形…";
    try {
      await load();
      if (request !== generation || !host.isConnected) return;
      const xml = new DOMParser().parseFromString(text, "text/xml");
      const node = xml.documentElement;
      if (xml.querySelector("parsererror") || !["mxfile", "mxGraphModel"].includes(node.nodeName)) {
        throw new Error("文件不是有效的图形 XML");
      }
      const pages = node.nodeName === "mxfile" ? Array.from(node.children).filter(n => n.nodeName === "diagram") : [];
      if (node.nodeName === "mxfile" && !pages.length) throw new Error("文件中没有图形页面");
      // 提前校验每页；官方解析器同时处理内嵌 mxGraphModel 与 deflate/base64 压缩格式。
      for (const page of pages.length ? pages : [node]) {
        const model = page.nodeName === "diagram" ? Editor.parseDiagramNode(page) : page;
        if (!model || model.nodeName !== "mxGraphModel" || !model.querySelector("root")) throw new Error("图形页面数据不完整");
      }
      host.replaceChildren();
      const toolbar = document.createElement("div");
      toolbar.className = "drawio-toolbar";
      const canvas = document.createElement("div");
      canvas.className = "drawio-canvas";
      // 官方 viewer 依据内联尺寸判断是否使用固定视口。
      canvas.style.width = "100%";
      canvas.style.height = "100%";
      host.append(toolbar, canvas);
      viewer = new GraphViewer(canvas, node, {
        lightbox: false, nav: false, resize: false, responsive: false,
        "auto-fit": true, "check-visible-state": false, "dark-mode": "light",
        center: true, border: 24,
      });
      if (!viewer.graph) throw new Error("图形初始化失败");
      viewer.graph.setEnabled(false);
      viewer.graph.setPanning(true);
      viewer.graph.panningHandler.useLeftButtonForPanning = true;
      viewer.graph.panningHandler.ignoreCell = true;
      // 所有外部链接交给宿主已有的跳转策略。
      viewer.graph.openLink = href => {
        if (/^https?:\/\//i.test(href)) {
          try { window.webkit.messageHandlers.ide.postMessage({type: "openExternal", url: href}); } catch (_) {}
        }
      };
      const button = (label, title, action) => {
        const item = document.createElement("button");
        item.type = "button";
        item.textContent = label;
        item.title = title;
        item.addEventListener("click", action);
        toolbar.appendChild(item);
      };
      button("−", "缩小图形", () => viewer.graph.zoomOut());
      button("+", "放大图形", () => viewer.graph.zoomIn());
      button("适合窗口", "将图形缩放到窗口内", () => {
        viewer.graph.view.scaleAndTranslate(1, 0, 0);
        viewer.positionGraph();
      });
      if (pages.length > 1) {
        const select = document.createElement("select");
        select.setAttribute("aria-label", "图形页面");
        pages.forEach((page, index) => {
          const option = document.createElement("option");
          option.value = String(index);
          option.textContent = page.getAttribute("name") || "第 " + (index + 1) + " 页";
          select.appendChild(option);
        });
        select.addEventListener("change", () => {
          try { viewer.selectPage(Number(select.value)); }
          catch (error) { clear(); errorMessage(host, error.message); }
        });
        toolbar.appendChild(select);
      }
      host.dataset.ready = "true";
    } catch (error) {
      if (request === generation && host.isConnected) {
        clear();
        errorMessage(host, error.message || String(error));
      }
    }
  }

  window.Drawio = {render, clear};
})();
