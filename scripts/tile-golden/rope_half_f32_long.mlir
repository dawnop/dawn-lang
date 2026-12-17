cuda_tile.module @m {
  entry @rope_half_f32_long(%arg0: tile<ptr<f32>>, %arg1: tile<ptr<f32>>, %arg2: tile<ptr<f32>>, %arg3: tile<i32>, %arg4: tile<ptr<f32>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = assume div_by<16>, %arg0 : tile<ptr<f32>>
    %3 = make_tensor_view %2, shape = [2, 1024, 128], strides = [131072, 128, 1] : tensor_view<2x1024x128xf32, strides=[131072, 128, 1]>
    %4 = make_partition_view %3 : partition_view<tile=(1x64x64), padding_value = zero, tensor_view<2x1024x128xf32, strides=[131072, 128, 1]>, dim_map=[0, 1, 2]>
    %5, %6, %7 = get_tile_block_id : tile<i32>
    %8, %9, %10 = get_tile_block_id : tile<i32>
    %11, %12 = load_view_tko weak %4[%5, %9, %1] token=%0 : partition_view<tile=(1x64x64), padding_value = zero, tensor_view<2x1024x128xf32, strides=[131072, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x64x64xf32>, token
    %13 = reshape %11 : tile<1x64x64xf32> -> tile<64x64xf32>
    %14 = constant <i32: 1> : tile<i32>
    %15, %16 = load_view_tko weak %4[%5, %9, %14] token=%0 : partition_view<tile=(1x64x64), padding_value = zero, tensor_view<2x1024x128xf32, strides=[131072, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x64x64xf32>, token
    %17 = reshape %15 : tile<1x64x64xf32> -> tile<64x64xf32>
    %18 = constant <i32: 0> : tile<i32>
    %19 = assume div_by<16>, %arg1 : tile<ptr<f32>>
    %20 = offset %19, %18 : tile<ptr<f32>>, tile<i32> -> tile<ptr<f32>>
    %21 = make_tensor_view %20, shape = [1024, 64], strides = [64, 1] : tensor_view<1024x64xf32, strides=[64, 1]>
    %22 = make_strided_view %21 : strided_view<tile=(64x64), traversal_strides=[1, 64], padding_value = zero, tensor_view<1024x64xf32, strides=[64, 1]>, dim_map=[0, 1]>
    %23, %24, %25 = get_tile_block_id : tile<i32>
    %26 = constant <i32: 64> : tile<i32>
    %27 = muli %24, %26 : tile<i32>
    %28 = addi %27, %arg3 : tile<i32>
    %29, %30 = load_view_tko weak %22[%28, %18] token=%0 : strided_view<tile=(64x64), traversal_strides=[1, 64], padding_value = zero, tensor_view<1024x64xf32, strides=[64, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<64x64xf32>, token
    %31 = constant <i32: 0> : tile<i32>
    %32 = assume div_by<16>, %arg2 : tile<ptr<f32>>
    %33 = offset %32, %31 : tile<ptr<f32>>, tile<i32> -> tile<ptr<f32>>
    %34 = make_tensor_view %33, shape = [1024, 64], strides = [64, 1] : tensor_view<1024x64xf32, strides=[64, 1]>
    %35 = make_strided_view %34 : strided_view<tile=(64x64), traversal_strides=[1, 64], padding_value = zero, tensor_view<1024x64xf32, strides=[64, 1]>, dim_map=[0, 1]>
    %36, %37, %38 = get_tile_block_id : tile<i32>
    %39 = constant <i32: 64> : tile<i32>
    %40 = muli %37, %39 : tile<i32>
    %41 = addi %40, %arg3 : tile<i32>
    %42, %43 = load_view_tko weak %35[%41, %31] token=%0 : strided_view<tile=(64x64), traversal_strides=[1, 64], padding_value = zero, tensor_view<1024x64xf32, strides=[64, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<64x64xf32>, token
    %44 = mulf %13, %29 rounding<nearest_even> : tile<64x64xf32>
    %45 = mulf %17, %42 rounding<nearest_even> : tile<64x64xf32>
    %46 = subf %44, %45 rounding<nearest_even> : tile<64x64xf32>
    %47 = mulf %13, %42 rounding<nearest_even> : tile<64x64xf32>
    %48 = mulf %17, %29 rounding<nearest_even> : tile<64x64xf32>
    %49 = addf %47, %48 rounding<nearest_even> : tile<64x64xf32>
    %50 = reshape %46 : tile<64x64xf32> -> tile<1x64x64xf32>
    %51 = assume div_by<16>, %arg4 : tile<ptr<f32>>
    %52 = make_tensor_view %51, shape = [2, 1024, 128], strides = [131072, 128, 1] : tensor_view<2x1024x128xf32, strides=[131072, 128, 1]>
    %53 = make_partition_view %52 : partition_view<tile=(1x64x64), padding_value = zero, tensor_view<2x1024x128xf32, strides=[131072, 128, 1]>, dim_map=[0, 1, 2]>
    %54, %55, %56 = get_tile_block_id : tile<i32>
    %57 = constant <i32: 2> : tile<i32>
    %58 = muli %56, %57 : tile<i32>
    %59 = store_view_tko weak %50, %53[%5, %9, %58] token=%0 : tile<1x64x64xf32>, partition_view<tile=(1x64x64), padding_value = zero, tensor_view<2x1024x128xf32, strides=[131072, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> token
    %60 = reshape %49 : tile<64x64xf32> -> tile<1x64x64xf32>
    %61 = constant <i32: 2> : tile<i32>
    %62 = muli %56, %61 : tile<i32>
    %63 = constant <i32: 1> : tile<i32>
    %64 = addi %62, %63 : tile<i32>
    %65 = store_view_tko weak %60, %53[%5, %9, %64] token=%59 : tile<1x64x64xf32>, partition_view<tile=(1x64x64), padding_value = zero, tensor_view<2x1024x128xf32, strides=[131072, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> token
    return
  }
}
