/**
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 *
 * @flow strict-local
 * @format
 */

import type {HostInstance} from '../../../src/private/types/HostInstance';
import type {SafeAreaInsetsChangeEvent} from '../../Types/CoreEventTypes';
import type {ViewProps} from './ViewPropTypes';

import TextAncestorContext from '../../Text/TextAncestorContext';
import Platform from '../../Utilities/Platform';
import useMergeRefs from '../../Utilities/useMergeRefs';
import ViewNativeComponent from './ViewNativeComponent';
import {Commands} from './ViewNativeComponent';
import * as React from 'react';
import {use} from 'react';
import {jsx} from 'react/jsx-runtime';

const warnOnRepeatedSafeAreaInsetsChanges: (
  onSafeAreaInsetsChange: (event: SafeAreaInsetsChangeEvent) => unknown,
) => (event: SafeAreaInsetsChangeEvent) => unknown = __DEV__
  ? require('../../../src/private/components/view/warnOnRepeatedSafeAreaInsetsChanges')
      .default
  : onSafeAreaInsetsChange => onSafeAreaInsetsChange;

export type ViewInstance = HostInstance;

type ViewPropsWithRef = {...ViewProps, ref?: React.RefSetter<ViewInstance>};

// Create the native element with the JSX runtime, which makes a props object
// without `key` the element's props, where JSX spread would copy it. Flow types
// `jsx` as opaque to require JSX; the typed constant lets Flow check the calls.
const createNativeViewElement: (
  type: typeof ViewNativeComponent,
  props: ViewPropsWithRef,
) => React.MixedElement =
  // $FlowFixMe[incompatible-type]
  jsx;

/**
 * The most fundamental component for building a UI. `View` is a container that
 * supports layout with flexbox, style, some touch handling, and accessibility
 * controls. `View` maps directly to the native view equivalent on whatever
 * platform React Native is running on, whether that is a `UIView`, `<div>`,
 * `android.view`, etc. `View` is designed to be nested inside other views and
 * can have 0 to many children of any type.
 *
 * @see https://reactnative.dev/docs/view
 */
component View(
  // Written out, not as `ViewPropsWithRef`, to keep that alias out of the
  // generated TypeScript API (`ReactNativeApi.d.ts`)
  ...props: {...ViewProps, ref?: React.RefSetter<ViewInstance>}
) {
  const hasTextAncestor = use(TextAncestorContext);

  const viewRef = React.useRef<?React.ElementRef<typeof View>>(null);

  const requestTVFocus = React.useCallback(() => {
    if (viewRef.current) {
      Commands.requestTVFocus(viewRef.current);
    }
  }, []);

  const setLocalRef = React.useCallback(
    (instance: HostInstance | null) => {
      // $FlowExpectedError[incompatible-type]
      viewRef.current = instance;

      if (instance != null) {
        // $FlowFixMe[prop-missing]
        // $FlowFixMe[unsafe-object-assign]
        Object.assign(instance, {
          requestTVFocus,
        });
      }
    },
    [requestTVFocus],
  );

  const mergedRef = useMergeRefs(setLocalRef, props.ref);

  // Pass the props through as they are when none needs remapping, which skips
  // copying them without the remapped keys. Keep this list in sync with the
  // destructuring below; the most common remapped props come first. In
  // development, `experimental_onSafeAreaInsetsChange` also takes the full
  // path, which wraps it. On TV, a ref (which gets `requestTVFocus`), the focus
  // props and the scroll snap props also take the full path, which remaps them.
  const hasRemappedProps =
    props.id !== undefined ||
    props['aria-label'] !== undefined ||
    props.accessibilityState !== undefined ||
    props.accessibilityValue !== undefined ||
    props['aria-hidden'] !== undefined ||
    props.tabIndex !== undefined ||
    props['aria-disabled'] !== undefined ||
    props['aria-selected'] !== undefined ||
    props['aria-busy'] !== undefined ||
    props['aria-checked'] !== undefined ||
    props['aria-expanded'] !== undefined ||
    props['aria-labelledby'] !== undefined ||
    props['aria-live'] !== undefined ||
    props['aria-modal'] !== undefined ||
    props['aria-valuemax'] !== undefined ||
    props['aria-valuemin'] !== undefined ||
    props['aria-valuenow'] !== undefined ||
    props['aria-valuetext'] !== undefined ||
    props.ref != null ||
    props.focusable !== undefined ||
    props.isTVSelectable !== undefined ||
    props.tvFocusable !== undefined ||
    props.hasTVPreferredFocus !== undefined ||
    props.scrollSnapAlign != null ||
    props.scrollSnapOffset != null ||
    (__DEV__ && props.experimental_onSafeAreaInsetsChange != null);

  if (!hasRemappedProps) {
    // Pass a copy in development, where React gives a keyed element's props a
    // `key` getter that warns, which the JSX runtime reports as a spread key;
    // the copy leaves the getter out.
    const actualView = createNativeViewElement(
      ViewNativeComponent,
      __DEV__ ? {...props} : props,
    );
    if (hasTextAncestor) {
      return (
        <TextAncestorContext value={false}>{actualView}</TextAncestorContext>
      );
    }
    return actualView;
  }

  const {
    accessibilityState,
    accessibilityValue,
    isTVSelectable,
    focusable,
    'aria-busy': ariaBusy,
    'aria-checked': ariaChecked,
    'aria-disabled': ariaDisabled,
    'aria-expanded': ariaExpanded,
    'aria-hidden': ariaHidden,
    'aria-label': ariaLabel,
    'aria-labelledby': ariaLabelledBy,
    'aria-live': ariaLive,
    'aria-modal': ariaModal,
    'aria-selected': ariaSelected,
    'aria-valuemax': ariaValueMax,
    'aria-valuemin': ariaValueMin,
    'aria-valuenow': ariaValueNow,
    'aria-valuetext': ariaValueText,
    id,
    tabIndex,
    ...otherProps
  } = props;

  const resolvedProps = otherProps as {...ViewPropsWithRef};

  const parsedAriaLabelledBy = ariaLabelledBy?.split(/\s*,\s*/g);
  if (parsedAriaLabelledBy !== undefined) {
    resolvedProps.accessibilityLabelledBy = parsedAriaLabelledBy;
  }

  if (ariaLabel !== undefined) {
    resolvedProps.accessibilityLabel = ariaLabel;
  }

  if (ariaLive !== undefined) {
    resolvedProps.accessibilityLiveRegion =
      ariaLive === 'off' ? 'none' : ariaLive;
  }

  if (ariaModal !== undefined) {
    resolvedProps.accessibilityViewIsModal = ariaModal;
  }

  if (ariaHidden !== undefined) {
    resolvedProps.accessibilityElementsHidden = ariaHidden;
    if (ariaHidden === true) {
      resolvedProps.importantForAccessibility = 'no-hide-descendants';
    }
  }

  if (id !== undefined) {
    resolvedProps.nativeID = id;
  }

  if (tabIndex !== undefined) {
    resolvedProps.focusable = !tabIndex;
  }

  if (
    accessibilityState != null ||
    ariaBusy != null ||
    ariaChecked != null ||
    ariaDisabled != null ||
    ariaExpanded != null ||
    ariaSelected != null
  ) {
    resolvedProps.accessibilityState = {
      busy: ariaBusy ?? accessibilityState?.busy,
      checked: ariaChecked ?? accessibilityState?.checked,
      disabled: ariaDisabled ?? accessibilityState?.disabled,
      expanded: ariaExpanded ?? accessibilityState?.expanded,
      selected: ariaSelected ?? accessibilityState?.selected,
    };
  }

  if (id !== undefined) {
    resolvedProps.nativeID = id;
  }

  if (tabIndex !== undefined) {
    resolvedProps.focusable = !tabIndex;
  }

  if (
    accessibilityState != null ||
    ariaBusy != null ||
    ariaChecked != null ||
    ariaDisabled != null ||
    ariaExpanded != null ||
    ariaSelected != null
  ) {
    resolvedProps.accessibilityState = {
      busy: ariaBusy ?? accessibilityState?.busy,
      checked: ariaChecked ?? accessibilityState?.checked,
      disabled: ariaDisabled ?? accessibilityState?.disabled,
      expanded: ariaExpanded ?? accessibilityState?.expanded,
      selected: ariaSelected ?? accessibilityState?.selected,
    };
  }

  if (
    accessibilityValue != null ||
    ariaValueMax != null ||
    ariaValueMin != null ||
    ariaValueNow != null ||
    ariaValueText != null
  ) {
    resolvedProps.accessibilityValue = {
      max: ariaValueMax ?? accessibilityValue?.max,
      min: ariaValueMin ?? accessibilityValue?.min,
      now: ariaValueNow ?? accessibilityValue?.now,
      text: ariaValueText ?? accessibilityValue?.text,
    };
  }

  if (Platform.OS === 'ios') {
    resolvedProps.isTVSelectable = focusable ?? isTVSelectable ?? false;
    delete resolvedProps.focusable;
  } else {
    // `tvFocusable` and `focusable` both set the native isFocusable flag, and
    // props are applied in ReadableNativeMap order, which is not stable. Sending
    // `focusable: false` next to `tvFocusable: true` (what TVFocusGuideView
    // does) lets whichever setter runs last win, so a guide can end up
    // non-focusable and FocusFinder then ignores it as a nextFocus* target.
    // Fall back to `tvFocusable` so both setters always agree.
    resolvedProps.focusable = focusable ?? resolvedProps.tvFocusable ?? false;
    delete resolvedProps.isTVSelectable;
  }

  // Views with scrollSnapAlign or scrollSnapOffset must not be flattened by
  // Fabric, otherwise the prop never reaches the native view and scroll
  // snapping breaks.
  if (
    resolvedProps.scrollSnapAlign != null ||
    resolvedProps.scrollSnapOffset != null
  ) {
    resolvedProps.collapsable = false;
  }

  if (__DEV__) {
    const onSafeAreaInsetsChange =
      resolvedProps.experimental_onSafeAreaInsetsChange;
    if (onSafeAreaInsetsChange != null) {
      resolvedProps.experimental_onSafeAreaInsetsChange =
        warnOnRepeatedSafeAreaInsetsChanges(onSafeAreaInsetsChange);
    }
  }

  const actualView = createNativeViewElement(
    ViewNativeComponent,
    resolvedProps.ref == null
      ? resolvedProps
      : {...resolvedProps, ref: mergedRef},
  );

  if (hasTextAncestor) {
    return (
      <TextAncestorContext value={false}>{actualView}</TextAncestorContext>
    );
  }
  return actualView;
}

View.displayName = 'View';

export default View;
