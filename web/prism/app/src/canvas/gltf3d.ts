// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A model file as something to draw, made from bytes that were inspected and
// from nothing else: no address is followed, no shader comes from a file,
// and an extension outside the list has no effect. A file's geometry,
// materials and pictures are made once and shared by every node that shows
// it; each node has its own parts, skeleton and movements. What is put on
// the graphics card of its geometry is what its home counted: one buffer
// for each accessor, whichever parts name it, and the shapes a part morphs
// to for that part alone.

import {
  AnimationClip,
  Bone,
  BufferAttribute,
  BufferGeometry,
  ClampToEdgeWrapping,
  type CompressedPixelFormat,
  CompressedTexture,
  Color,
  DoubleSide,
  FrontSide,
  Group,
  InterpolateDiscrete,
  InterpolateLinear,
  Line,
  LineBasicMaterial,
  LineLoop,
  LineSegments,
  LinearFilter,
  LinearMipmapLinearFilter,
  LinearMipmapNearestFilter,
  type Material,
  Matrix4,
  Mesh,
  MeshBasicMaterial,
  MeshPhysicalMaterial,
  MeshStandardMaterial,
  MirroredRepeatWrapping,
  NearestFilter,
  NearestMipmapLinearFilter,
  NearestMipmapNearestFilter,
  NumberKeyframeTrack,
  type Object3D,
  Points,
  PointsMaterial,
  QuaternionKeyframeTrack,
  type RGBAFormat,
  RepeatWrapping,
  SRGBColorSpace,
  Skeleton,
  Texture,
  VectorKeyframeTrack,
} from "three";

import { own } from "./checked.ts";
import { ATTRIBUTES, type GltfMaterial, type GltfPrimitive, type GltfTextureInfo, type Inspected, OF_SHAPES, type Picture, elements, isSrgb, pictureOf, samplerOf } from "./glb.ts";
import { MorphedPart, type Patch, type Reach, SkinnedPart, morphed, patchesOf, strokesOf } from "./shaped3d.ts";

/** A texture as a graphics card holds it: a level at a time from the largest, each in the blocks of one compressed format or in plain pixels. */
export interface Levels {
  format: CompressedPixelFormat | typeof RGBAFormat;
  width: number;
  height: number;
  levels: { data: Uint8Array<ArrayBuffer>; width: number; height: number }[];
}

/** What a texture is made of: a picture an engine decoded, or the levels a transcoder made. */
export type Drawable = TexImageSource | Levels;

/** Makes a picture of a file ready to be put on a graphics card, at the size this screen holds it. */
export type Decode = (picture: Picture) => Promise<Drawable>;

/** A texture of what was decoded or transcoded: levels go to the graphics card as they are. */
export function textureOf(source: Drawable): Texture {
  if (!("levels" in source)) return new Texture(source as unknown as HTMLImageElement);
  const made = new CompressedTexture(source.levels, source.width, source.height, source.format as CompressedPixelFormat);
  // Its smaller copies are the levels it came with: none is worked out.
  made.generateMipmaps = false;
  return made;
}

/** A texture of its own over the picture another one shows, which goes to the graphics card once for all that are read alike. */
export function another(shown: Texture, change: (made: Texture) => void): Texture {
  const made = shown.clone();
  change(made);
  made.needsUpdate = true;
  return made;
}

/** A picture decoded by the engine, scaled as it is decoded where this screen must. A KTX2 texture is none: a transcoder makes it. */
export const decode: Decode = async ({ media, bytes, width, height, shrink }) => {
  const sized: ImageBitmapOptions = shrink > 1 ? { resizeWidth: Math.ceil(width / shrink), resizeHeight: Math.ceil(height / shrink), resizeQuality: "high" } : {};
  return createImageBitmap(new Blob([bytes as Uint8Array<ArrayBuffer>], { type: `image/${media}` }), sized);
};

/** What a part of a drawn model says of itself, for a ray that meets it. */
export interface PartData {
  node_index: number;
  part_name?: string;
  mesh: number;
  primitive: number;
  /** It is skinned or morphed: no point of the file corresponds to a place on it. */
  shaped: boolean;
}

/** One node's own drawing of a file. */
export interface Instance {
  root: Group;
  /** The file's nodes, by their index. */
  nodes: Object3D[];
  /** The file's movements, for this instance's nodes. */
  clips: AnimationClip[];
  /** Lets go of what is this instance's alone: its skeletons. */
  dispose(): void;
}

/** A file made ready: what is shared by everything that shows it. */
export interface Model {
  /** Makes one node's own drawing of it. */
  instance(): Instance;
  /** Pictures that are not drawn on this screen, and why. */
  missing: string[];
  /** The bytes of the buffers that were made of its geometry: what its file's header says a screen makes (`Inspected.upload_bytes`). */
  geometry_bytes: number;
  /** What its pictures take there: of those that could be read, what its file's header says (`Inspected.texture_upload_bytes`). */
  texture_bytes: number;
  dispose(): void;
}

const WRAP = { 10497: RepeatWrapping, 33071: ClampToEdgeWrapping, 33648: MirroredRepeatWrapping } as const;
const FILTER = { 9728: NearestFilter, 9729: LinearFilter, 9984: NearestMipmapNearestFilter, 9985: LinearMipmapNearestFilter, 9986: NearestMipmapLinearFilter, 9987: LinearMipmapLinearFilter } as const;
const PATHS: Record<string, string> = { translation: "position", rotation: "quaternion", scale: "scale", weights: "morphTargetInfluences" };

type Extended = Record<string, Record<string, unknown> | undefined>;
const number = (value: unknown, otherwise: number): number => (typeof value === "number" ? value : otherwise);

/** A strip or a fan, as the triangles it draws: each names its three points, by numbers as wide as `points` needs. */
function triangles(mode: number, drawn: number, points: number, index: (nth: number) => number): Uint16Array | Uint32Array {
  const made = new (points > 65_535 ? Uint32Array : Uint16Array)(Math.max(0, drawn - 2) * 3);
  for (let nth = 2; nth < drawn; nth++) {
    const corners = mode === 6 ? [index(0), index(nth - 1), index(nth)] : nth % 2 === 0 ? [index(nth - 2), index(nth - 1), index(nth)] : [index(nth - 1), index(nth - 2), index(nth)];
    made.set(corners, (nth - 2) * 3);
  }
  return made;
}

/** Makes an inspected file ready to draw. */
export async function buildModel(file: Inspected, decodes: Decode = decode): Promise<Model> {
  const { json } = file;
  const missing: string[] = [];
  const disposed: { dispose(): void }[] = [];

  const sources = await Promise.all(
    file.pictures.map(async (picture) => {
      const made = await decodes(picture).catch(() => undefined);
      if (!made) missing.push(picture.media === "ktx2" ? "A compressed texture of it could not be read." : "A picture of it could not be read.");
      return made;
    }),
  );
  // One for each picture, whatever its textures are: what they share is put on the graphics card once for each way it is read.
  const shown = sources.map((source) => {
    const made = source && textureOf(source);
    if (made) made.flipY = false;
    return made;
  });
  const textures = (json.textures ?? []).map((texture) => {
    const nth = pictureOf(texture);
    const source = shown[nth];
    if (!source) return undefined;
    const sampler = samplerOf(json, texture);
    const made = another(source, (made) => {
      made.wrapS = WRAP[sampler.wrapS];
      made.wrapT = WRAP[sampler.wrapT];
      made.magFilter = FILTER[sampler.magFilter];
      made.minFilter = FILTER[sampler.minFilter];
    });
    disposed.push(made);
    return { made, srgb: isSrgb(file.pictures[nth] as Picture) };
  });

  /** A texture where a material names one, laid as the material says. */
  function textured(info: GltfTextureInfo | undefined, colour = false): Texture | null {
    const shared = info ? textures[info.index] : undefined;
    if (!info || !shared) return null;
    const moved = (info.extensions as Extended | undefined)?.KHR_texture_transform;
    if (!moved && (info.texCoord ?? 0) === 0 && !colour) return shared.made;
    const made = another(shared.made, (made) => {
      made.channel = number(moved?.texCoord, info.texCoord ?? 0);
      // A colour that says it is linear is drawn as it is.
      if (colour && shared.srgb) made.colorSpace = SRGBColorSpace;
      if (Array.isArray(moved?.offset)) made.offset.fromArray(moved.offset as number[]);
      if (typeof moved?.rotation === "number") made.rotation = moved.rotation;
      if (Array.isArray(moved?.scale)) made.repeat.fromArray(moved.scale as number[]);
    });
    disposed.push(made);
    return made;
  }

  function material(said: GltfMaterial | undefined): Material {
    const extended = (said?.extensions ?? {}) as Extended;
    const pbr = said?.pbrMetallicRoughness ?? {};
    const [r = 1, g = 1, b = 1, a = 1] = pbr.baseColorFactor ?? [];
    const common = { color: new Color().setRGB(r, g, b), opacity: a, map: textured(pbr.baseColorTexture, true), side: said?.doubleSided ? DoubleSide : FrontSide, transparent: said?.alphaMode === "BLEND", alphaTest: said?.alphaMode === "MASK" ? (said.alphaCutoff ?? 0.5) : 0 };
    if (extended.KHR_materials_unlit) return new MeshBasicMaterial(common);
    const [er = 0, eg = 0, eb = 0] = said?.emissiveFactor ?? [];
    const standard = {
      ...common,
      metalness: pbr.metallicFactor ?? 1,
      roughness: pbr.roughnessFactor ?? 1,
      metalnessMap: textured(pbr.metallicRoughnessTexture),
      roughnessMap: textured(pbr.metallicRoughnessTexture),
      normalMap: textured(said?.normalTexture),
      aoMap: textured(said?.occlusionTexture),
      aoMapIntensity: said?.occlusionTexture?.strength ?? 1,
      emissive: new Color().setRGB(er, eg, eb),
      emissiveMap: textured(said?.emissiveTexture, true),
      emissiveIntensity: number(extended.KHR_materials_emissive_strength?.emissiveStrength, 1),
    };
    const { KHR_materials_ior: ior, KHR_materials_specular: specular, KHR_materials_clearcoat: clearcoat, KHR_materials_sheen: sheen, KHR_materials_transmission: transmission } = extended;
    if (!ior && !specular && !clearcoat && !sheen && !transmission) return new MeshStandardMaterial(standard);
    const made = new MeshPhysicalMaterial(standard);
    if (ior) made.ior = number(ior.ior, 1.5);
    if (specular) {
      made.specularIntensity = number(specular.specularFactor, 1);
      if (Array.isArray(specular.specularColorFactor)) made.specularColor.fromArray(specular.specularColorFactor as number[]);
      made.specularIntensityMap = textured(specular.specularTexture as GltfTextureInfo | undefined);
      made.specularColorMap = textured(specular.specularColorTexture as GltfTextureInfo | undefined, true);
    }
    if (clearcoat) {
      made.clearcoat = number(clearcoat.clearcoatFactor, 0);
      made.clearcoatRoughness = number(clearcoat.clearcoatRoughnessFactor, 0);
      made.clearcoatMap = textured(clearcoat.clearcoatTexture as GltfTextureInfo | undefined);
      made.clearcoatRoughnessMap = textured(clearcoat.clearcoatRoughnessTexture as GltfTextureInfo | undefined);
      made.clearcoatNormalMap = textured(clearcoat.clearcoatNormalTexture as GltfTextureInfo | undefined);
    }
    if (sheen) {
      made.sheen = 1;
      if (Array.isArray(sheen.sheenColorFactor)) made.sheenColor.fromArray(sheen.sheenColorFactor as number[]);
      made.sheenRoughness = number(sheen.sheenRoughnessFactor, 0);
      made.sheenColorMap = textured(sheen.sheenColorTexture as GltfTextureInfo | undefined, true);
      made.sheenRoughnessMap = textured(sheen.sheenRoughnessTexture as GltfTextureInfo | undefined);
    }
    if (transmission) {
      made.transmission = number(transmission.transmissionFactor, 0);
      made.transmissionMap = textured(transmission.transmissionTexture as GltfTextureInfo | undefined);
    }
    return made;
  }
  const materials = (json.materials ?? []).map(material);
  const plain = material(undefined);
  disposed.push(plain, ...materials);

  let geometry_bytes = 0;
  /** Counts a buffer that was made, as it is made. */
  const counted = (made: BufferAttribute): BufferAttribute => {
    geometry_bytes += made.array.byteLength;
    return made;
  };
  /** One buffer for each accessor a part is drawn by: every part that names the accessor shares it. */
  const buffers = new Map<number, BufferAttribute>();
  function buffer(index: number): BufferAttribute {
    let made = buffers.get(index);
    if (!made) {
      const { array, size, normalized } = elements(file, index);
      buffers.set(index, (made = counted(new BufferAttribute(array, size, normalized))));
    }
    return made;
  }

  /** Of each shape of triangles that joints or morphs can move, the patches a ray takes it in. */
  const patches = new Map<BufferGeometry, Patch>();
  /** Of each shape of lines or dots that morphs can move, where they can be. */
  const strokes = new Map<BufferGeometry, Reach>();
  function geometry(primitive: GltfPrimitive): BufferGeometry {
    const made = new BufferGeometry();
    for (const [name, index] of Object.entries(primitive.attributes)) {
      const to = own(ATTRIBUTES, name)?.as;
      if (to !== undefined) made.setAttribute(to, buffer(index));
    }
    const mode = primitive.mode ?? 4;
    const points = made.getAttribute("position").count;
    if (mode === 5 || mode === 6) {
      // A strip or a fan is drawn as the triangles it makes: their order is written out, in place of the order its file has.
      const order = primitive.indices === undefined ? undefined : elements(file, primitive.indices).array;
      made.setIndex(counted(new BufferAttribute(triangles(mode, order?.length ?? points, points, (nth) => (order ? (order[nth] as number) : nth)), 1)));
    } else if (primitive.indices !== undefined) made.setIndex(buffer(primitive.indices));
    // The shapes it morphs to are this primitive's own, whichever share an accessor: each a place for every point, and nothing where a shape says nothing.
    const targets = primitive.targets ?? [];
    for (const from of OF_SHAPES) {
      if (!targets.some((target) => target[from] !== undefined)) continue;
      made.morphAttributes[from === "POSITION" ? "position" : "normal"] = targets.map((target) => {
        const index = target[from];
        return counted(new BufferAttribute(index === undefined ? new Float32Array(points * 3) : (elements(file, index).array as Float32Array), 3));
      });
    }
    made.morphTargetsRelative = true;
    if (mode >= 4 && (made.getAttribute("skinIndex") || made.morphAttributes.position)) patches.set(made, patchesOf(made));
    else if (made.morphAttributes.position) strokes.set(made, strokesOf(made));
    disposed.push(made);
    return made;
  }
  /** A material for a part whose file gives it no normals: each face is lit as it lies, and no buffer is made for it. */
  const faceted = new Map<Material, Material>();
  function flat(of: Material): Material {
    let made = faceted.get(of);
    if (!made) {
      made = of.clone();
      (made as MeshStandardMaterial).flatShading = true;
      faceted.set(of, made);
      disposed.push(made);
    }
    return made;
  }
  const geometries = (json.meshes ?? []).map((mesh) => mesh.primitives.map(geometry));
  const lines = new LineBasicMaterial();
  const dots = new PointsMaterial({ size: 2, sizeAttenuation: false });
  disposed.push(lines, dots);

  const joints = new Set((json.skins ?? []).flatMap((skin) => skin.joints));
  /** Every node a movement moves, and all below it. */
  const tracks = (json.animations ?? []).map((animation) =>
    animation.channels.flatMap(({ sampler, target }) => {
      const path = own(PATHS, target.path);
      const sampled = animation.samplers[sampler];
      if (path === undefined || target.node === undefined || !sampled) return [];
      const times = elements(file, sampled.input).array as Float32Array;
      const read = elements(file, sampled.output);
      let values = Float32Array.from(read.array, read.normalized ? (value) => value / (2 ** (8 * read.array.BYTES_PER_ELEMENT) - 1) : (value) => value);
      // A cubic spline holds a tangent before and after each value: the values alone are joined by straight lines.
      if (sampled.interpolation === "CUBICSPLINE") {
        const each = values.length / times.length / 3;
        values = values.filter((_, at) => Math.floor(at / each) % 3 === 1);
      }
      return [{ node: target.node, path, times, values, steps: sampled.interpolation === "STEP" }];
    }),
  );

  function instance(): Instance {
    const nodes: Object3D[] = (json.nodes ?? []).map((said, index) => {
      const made = joints.has(index) ? new Bone() : new Group();
      made.name = said.name ?? "";
      if (said.matrix) new Matrix4().fromArray(said.matrix).decompose(made.position, made.quaternion, made.scale);
      else {
        if (said.translation) made.position.fromArray(said.translation);
        if (said.rotation) made.quaternion.fromArray(said.rotation);
        if (said.scale) made.scale.fromArray(said.scale);
      }
      return made;
    });
    const root = new Group();
    const inner = new Set((json.nodes ?? []).flatMap((said) => said.children ?? []));
    (json.nodes ?? []).forEach((said, index) => {
      for (const child of said.children ?? []) (nodes[index] as Object3D).add(nodes[child] as Object3D);
      if (!inner.has(index)) root.add(nodes[index] as Object3D);
    });
    const skeletons = (json.skins ?? []).map((skin) => {
      const inverses = skin.inverseBindMatrices === undefined ? undefined : elements(file, skin.inverseBindMatrices).array;
      return new Skeleton(
        skin.joints.map((joint) => nodes[joint] as Bone),
        skin.joints.map((_, nth) => (inverses ? new Matrix4().fromArray(inverses, nth * 16) : new Matrix4())),
      );
    });
    root.updateMatrixWorld(true);
    (json.nodes ?? []).forEach((said, index) => {
      const mesh = said.mesh === undefined ? undefined : json.meshes?.[said.mesh];
      if (!mesh || said.mesh === undefined) return;
      const skeleton = skeletons[said.skin ?? -1];
      for (const [nth, primitive] of mesh.primitives.entries()) {
        const shape = geometries[said.mesh]?.[nth] as BufferGeometry;
        const mode = primitive.mode ?? 4;
        const lit = materials[primitive.material ?? -1] ?? plain;
        const drawn = mode >= 4 && !(lit instanceof MeshBasicMaterial) && !shape.getAttribute("normal") ? flat(lit) : lit;
        const [whole, reach] = [patches.get(shape), strokes.get(shape)];
        let part: Mesh | Line | Points;
        if (mode === 0) part = new Points(shape, dots);
        else if (mode === 1) part = new LineSegments(shape, lines);
        else if (mode === 2) part = new LineLoop(shape, lines);
        else if (mode === 3) part = new Line(shape, lines);
        else if (skeleton && whole) {
          const skinned = new SkinnedPart(shape, drawn, whole);
          skinned.bind(skeleton, skinned.matrixWorld);
          part = skinned;
        } else if (whole && shape.morphAttributes.position) part = new MorphedPart(shape, drawn, whole);
        else part = new Mesh(shape, drawn);
        if (reach && !(part instanceof Mesh)) morphed(part, reach);
        const weights = said.weights ?? mesh.weights;
        if (weights && part.morphTargetInfluences) part.morphTargetInfluences = [...weights];
        const morphs = (primitive.targets?.length ?? 0) > 0;
        part.userData.part = { node_index: index, mesh: said.mesh, primitive: nth, shaped: part instanceof SkinnedPart || morphs, ...(said.name ? { part_name: said.name } : {}) } satisfies PartData;
        (nodes[index] as Object3D).add(part);
      }
    });
    const clips = (json.animations ?? []).map((animation, nth) => {
      const made = (tracks[nth] ?? []).flatMap(({ node, path, times, values, steps }) => {
        const mode = steps ? InterpolateDiscrete : InterpolateLinear;
        const target = nodes[node] as Object3D;
        if (path === "morphTargetInfluences") return target.children.filter((child) => child.userData.part).map((child) => new NumberKeyframeTrack(`${child.uuid}.${path}`, times, values, mode));
        return [path === "quaternion" ? new QuaternionKeyframeTrack(`${target.uuid}.${path}`, times, values, mode) : new VectorKeyframeTrack(`${target.uuid}.${path}`, times, values, mode)];
      });
      return new AnimationClip(animation.name ?? `Movement ${nth + 1}`, -1, made);
    });
    return { root, nodes, clips, dispose: () => skeletons.forEach((skeleton) => skeleton.dispose()) };
  }

  return {
    instance,
    missing: [...new Set(missing)],
    geometry_bytes,
    texture_bytes: file.pictures.reduce((sum, { charge, uploads }, nth) => (sources[nth] ? sum + charge * uploads : sum), 0),
    dispose: () => {
      for (const one of disposed) one.dispose();
      for (const source of sources) (source as Partial<ImageBitmap> | undefined)?.close?.();
    },
  };
}
