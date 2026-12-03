export const MARKET_CATEGORIES = [
  'All',
  'Vegetables',
  'Fruits',
  'Grains',
  'Pulses',
  'Spices',
  'Oilseeds',
  'Commercial crops',
  'Others',
] as const;

export type MarketCategory = typeof MARKET_CATEGORIES[number];

const aliases: Record<Exclude<MarketCategory, 'All' | 'Others'>, string[]> = {
  Vegetables: [
    'ash gourd', 'bitter gourd', 'bottle gourd', 'brinjal', 'cabbage', 'capsicum',
    'carrot', 'cauliflower', 'cluster beans', 'cucumber', 'drumstick', 'eggplant',
    'french beans', 'green chilli', 'okra', 'onion', 'peas', 'potato', 'pumpkin',
    'radish', 'ridge gourd', 'snake gourd', 'tomato', 'tapioca', 'yam',
  ],
  Fruits: [
    'apple', 'banana', 'citrus', 'coconut', 'grapes', 'guava', 'lemon', 'lime',
    'mango', 'orange', 'papaya', 'pineapple', 'pomegranate', 'sapota', 'watermelon',
  ],
  Grains: [
    'bajra', 'barley', 'jowar', 'maize', 'millet', 'paddy', 'ragi', 'rice', 'wheat',
  ],
  Pulses: [
    'arhar', 'black gram', 'chana', 'chickpea', 'cowpea', 'gram', 'green gram',
    'dry peas', 'lentil', 'masoor', 'moong', 'pigeon pea', 'peas dry', 'red gram', 'tur', 'urad',
  ],
  Spices: [
    'cardamom', 'chilli', 'chillies', 'cinnamon', 'clove', 'coriander', 'cumin',
    'dry chilli', 'fennel', 'fenugreek', 'garlic', 'ginger', 'pepper', 'turmeric',
  ],
  Oilseeds: [
    'castor seed', 'copra', 'groundnut', 'linseed', 'mustard', 'niger seed',
    'oilseeds', 'sesame', 'soyabean', 'soybean', 'sunflower', 'safflower',
  ],
  'Commercial crops': [
    'arecanut', 'coffee', 'cotton', 'jute', 'rubber', 'sugarcane', 'tea', 'tobacco',
  ],
};

function normalizedCommodity(value: string) {
  return value.trim().toLocaleLowerCase()
    .replace(/[()_-]+/g, ' ')
    .replace(/[^a-z0-9 ]/g, '')
    .replace(/\s+/g, ' ')
    .trim();
}

export function marketCategoryForCommodity(value: string): Exclude<MarketCategory, 'All'> {
  const commodity = normalizedCommodity(value);
  if (commodity === 'peas dry' || commodity === 'dry peas') return 'Pulses';
  if (commodity === 'soyabean' || commodity === 'soybean') return 'Oilseeds';
  for (const [category, names] of Object.entries(aliases) as Array<[Exclude<MarketCategory, 'All' | 'Others'>, string[]]>) {
    if (names.some((name) => {
      const alias = normalizedCommodity(name);
      return commodity === alias || commodity.startsWith(`${alias} `) || commodity.endsWith(` ${alias}`);
    })) return category;
  }
  return 'Others';
}

export function canonicalMarketCommodityName(value: string): string {
  const commodity = normalizedCommodity(value);
  if (commodity === 'soyabean' || commodity === 'soybean') return 'Soybean';
  if (commodity === 'peas dry' || commodity === 'dry peas') return 'Dry Peas';
  if (commodity === 'sweet potato') return 'Sweet Potato';
  if (commodity === 'potato') return 'Potato';
  return value.trim();
}
