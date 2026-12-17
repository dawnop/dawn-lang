cuda_tile.module @m {
  entry @fused_rmsnorm_f16_tail(%arg0: tile<ptr<f16>>, %arg1: tile<ptr<f16>>, %arg2: tile<ptr<f32>>, %arg3: tile<f32>, %arg4: tile<ptr<f16>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = assume div_by<16>, %arg0 : tile<ptr<f16>>
    %3 = make_tensor_view %2, shape = [3, 255], strides = [255, 1] : tensor_view<3x255xf16, strides=[255, 1]>
    %4 = make_partition_view %3 : partition_view<tile=(1x256), padding_value = zero, tensor_view<3x255xf16, strides=[255, 1]>, dim_map=[0, 1]>
    %5, %6, %7 = get_tile_block_id : tile<i32>
    %8, %9 = load_view_tko weak %4[%5, %1] token=%0 : partition_view<tile=(1x256), padding_value = zero, tensor_view<3x255xf16, strides=[255, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x256xf16>, token
    %10 = assume div_by<16>, %arg1 : tile<ptr<f16>>
    %11 = make_tensor_view %10, shape = [3, 255], strides = [255, 1] : tensor_view<3x255xf16, strides=[255, 1]>
    %12 = make_partition_view %11 : partition_view<tile=(1x256), padding_value = zero, tensor_view<3x255xf16, strides=[255, 1]>, dim_map=[0, 1]>
    %13, %14 = load_view_tko weak %12[%5, %1] token=%0 : partition_view<tile=(1x256), padding_value = zero, tensor_view<3x255xf16, strides=[255, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x256xf16>, token
    %15 = ftof %8 rounding<nearest_even> : tile<1x256xf16> -> tile<1x256xf32>
    %16 = ftof %13 rounding<nearest_even> : tile<1x256xf16> -> tile<1x256xf32>
    %17 = addf %15, %16 rounding<nearest_even> : tile<1x256xf32>
    %18 = mulf %17, %17 rounding<nearest_even> : tile<1x256xf32>
    %19 = reshape %18 : tile<1x256xf32> -> tile<256xf32>
    %20 = reduce %19 dim=0 identities=[0.0 : f32] : tile<256xf32> -> tile<f32> (%21: tile<f32>, %22: tile<f32>) {
      %23 = addf %21, %22 rounding<nearest_even> : tile<f32>
      yield %23 : tile<f32>
    }
    %24 = constant <f32: 255.0> : tile<f32>
    %25 = divf %20, %24 rounding<nearest_even> : tile<f32>
    %26 = addf %25, %arg3 rounding<nearest_even> : tile<f32>
    %27 = sqrt %26 rounding<nearest_even> : tile<f32>
    %28 = assume div_by<16>, %arg2 : tile<ptr<f32>>
    %29 = make_tensor_view %28, shape = [1, 255], strides = [255, 1] : tensor_view<1x255xf32, strides=[255, 1]>
    %30 = make_partition_view %29 : partition_view<tile=(1x256), padding_value = zero, tensor_view<1x255xf32, strides=[255, 1]>, dim_map=[0, 1]>
    %31, %32 = load_view_tko weak %30[%1, %1] token=%0 : partition_view<tile=(1x256), padding_value = zero, tensor_view<1x255xf32, strides=[255, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x256xf32>, token
    %33 = reshape %27 : tile<f32> -> tile<1x1xf32>
    %34 = broadcast %33 : tile<1x1xf32> -> tile<1x256xf32>
    %35 = divf %17, %34 rounding<nearest_even> : tile<1x256xf32>
    %36 = mulf %35, %31 rounding<nearest_even> : tile<1x256xf32>
    %37 = ftof %36 rounding<nearest_even> : tile<1x256xf32> -> tile<1x256xf16>
    %38 = assume div_by<16>, %arg4 : tile<ptr<f16>>
    %39 = make_tensor_view %38, shape = [3, 255], strides = [255, 1] : tensor_view<3x255xf16, strides=[255, 1]>
    %40 = make_partition_view %39 : partition_view<tile=(1x256), padding_value = zero, tensor_view<3x255xf16, strides=[255, 1]>, dim_map=[0, 1]>
    %41, %42, %43 = get_tile_block_id : tile<i32>
    %44 = store_view_tko weak %37, %40[%5, %42] token=%0 : tile<1x256xf16>, partition_view<tile=(1x256), padding_value = zero, tensor_view<3x255xf16, strides=[255, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
